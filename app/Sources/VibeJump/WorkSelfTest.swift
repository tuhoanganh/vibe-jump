import Foundation

/// Checks for the SessionWork reducer. The bodies have the shape of the real hook payloads captured on this Local Machine,
/// with the paths and ids rewritten, so no sample carries a local name.
extension SelfTest {
    private static let workSession = "wk1"
    private static let workCwd = "/work/app"

    static func checkWork() {
        checkWorkDecode()
        checkWorkTasks()
        checkWorkSubagents()
        checkWorkRetention()
        checkWorkCaps()
        checkWorkFormatting()
        checkWorkOnTable()
    }

    private static func workJSON(_ object: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: object)) ?? Data() }

    static func workEvent(_ name: String, _ extra: [String: Any] = [:]) -> HookEvent {
        var object: [String: Any] = ["session_id": workSession, "cwd": workCwd,
                                     "transcript_path": "\(workCwd)/\(workSession).jsonl", "hook_event_name": name,
                                     "prompt_id": "p-1"]
        object.merge(extra) { _, new in new }
        return (try? HookEvent.decode(from: workJSON(object))) ?? HookEvent(sessionId: workSession, cwd: workCwd, transcriptPath: "/t", permissionMode: nil, kind: .unrecognized(name: name))
    }

    static func pre(_ tool: String, _ input: [String: Any], useId: String = "toolu_1", agent: (String, String)? = nil) -> HookEvent {
        var extra: [String: Any] = ["tool_name": tool, "tool_input": input, "tool_use_id": useId]
        if let agent { extra["agent_id"] = agent.0; extra["agent_type"] = agent.1 }
        return workEvent("PreToolUse", extra)
    }

    static func post(_ tool: String, _ input: [String: Any], _ response: [String: Any], useId: String = "toolu_1", agent: (String, String)? = nil) -> HookEvent {
        var extra: [String: Any] = ["tool_name": tool, "tool_input": input, "tool_response": response, "tool_use_id": useId]
        if let agent { extra["agent_id"] = agent.0; extra["agent_type"] = agent.1 }
        return workEvent("PostToolUse", extra)
    }

    private static func agentInput(_ description: String, type: String = "general-purpose", model: String? = nil,
                                   effort: String? = nil, background: Bool = false) -> [String: Any] {
        var input: [String: Any] = ["description": description, "prompt": promptSecretText,
                                    "subagent_type": type, "run_in_background": background]
        if let model { input["model"] = model }
        if let effort { input["effort"] = effort }
        return input
    }

    private static let promptSecretText = "Never shown: the whole subagent brief, which the card must not keep."

    private static func reduce(_ events: [HookEvent], at: Date = Date()) -> SessionWork {
        var work = SessionWork()
        for event in events { work.apply(event, at: at) }
        return work
    }

    private static func checkWorkDecode() {
        let start = workEvent("SubagentStart", ["agent_id": "a1", "agent_type": "Explore"])
        check("SubagentStart decodes its agent", start.kind == .subagentStart(AgentOrigin(id: "a1", type: "Explore"))
              && start.agent == AgentOrigin(id: "a1", type: "Explore"))
        let stop = workEvent("SubagentStop", ["agent_id": "a1", "agent_type": "Explore", "effort": ["level": "medium"],
                                              "agent_transcript_path": "\(workCwd)/subagents/agent-a1.jsonl"])
        check("SubagentStop decodes its agent", stop.kind == .subagentStop(AgentOrigin(id: "a1", type: "Explore")))
        check("a SubagentStop effort is the subagent's, so it never becomes the session badge", stop.effort == nil)
        check("a main-thread effort still decodes", workEvent("Stop", ["effort": ["level": "xhigh"]]).effort == "xhigh")
        let created = workEvent("TaskCreated", ["task_id": "1", "task_subject": "alpha task", "task_description": "d"])
        check("TaskCreated decodes its task", created.kind == .taskCreated(TaskNote(id: "1", subject: "alpha task")))
        check("TaskCompleted decodes its task",
              workEvent("TaskCompleted", ["task_id": "2", "task_subject": "bravo task", "task_description": "d"]).kind
              == .taskCompleted(TaskNote(id: "2", subject: "bravo task")))
        check("a SubagentStart without an agent id is unrecognized",
              workEvent("SubagentStart", ["agent_type": "Explore"]).kind == .unrecognized(name: "SubagentStart"))
        let inside = pre("Bash", ["command": "ls", "description": "List files"], agent: ("a1", "Explore"))
        check("a tool call inside a subagent carries its agent", inside.agent == AgentOrigin(id: "a1", type: "Explore"))
        check("a main-thread tool call carries none", pre("Bash", ["command": "ls"]).agent == nil)
    }

    private static func checkWorkTasks() {
        func create(_ id: String, _ subject: String, activeForm: String) -> [HookEvent] {
            [pre("TaskCreate", ["subject": subject, "description": "d", "activeForm": activeForm], useId: "tc-\(id)"),
             post("TaskCreate", ["subject": subject, "description": "d", "activeForm": activeForm],
                  ["task": ["id": id, "subject": subject, "description": "d"]], useId: "tc-\(id)")]
        }
        func update(_ id: String, _ fields: [String: Any]) -> HookEvent {
            var input: [String: Any] = ["taskId": id]
            input.merge(fields) { _, new in new }
            return post("TaskUpdate", input, ["success": true, "taskId": id])
        }

        var events = create("1", "alpha task", activeForm: "doing alpha")
        events += create("2", "bravo task", activeForm: "doing bravo")
        events += create("3", "charlie task", activeForm: "doing charlie")
        let created = reduce(events)
        check("three TaskCreate calls give three open tasks in creation order",
              created.tasks.map(\.id) == ["1", "2", "3"] && created.tasks.allSatisfy { $0.state == .pending }
              && created.taskSummary == "3 open", "\(created.tasks.map(\.id)) \(String(describing: created.taskSummary))")
        check("the task row keeps its active form for the tooltip", created.tasks.first?.activeForm == "doing alpha")

        let worked = reduce(events + [update("1", ["status": "in_progress"]), update("2", ["status": "completed"])])
        check("TaskUpdate moves a task through its states",
              worked.tasks.map(\.state) == [.inProgress, .completed, .pending]
              && worked.taskSummary == "1 done, 1 in progress, 1 open", "\(String(describing: worked.taskSummary))")

        let renamed = reduce(events + [update("3", ["subject": "charlie renamed", "activeForm": "doing charlie again"])])
        check("TaskUpdate renames a task and keeps its state",
              renamed.tasks.last?.subject == "charlie renamed" && renamed.tasks.last?.activeForm == "doing charlie again"
              && renamed.tasks.last?.state == .pending)

        let deleted = reduce(events + [update("3", ["status": "deleted"])])
        check("a deleted task leaves the list", deleted.tasks.map(\.id) == ["1", "2"])
        check("an update for an unknown task changes nothing", reduce(events + [update("99", ["status": "completed"])]).tasks == created.tasks)

        let accelerated = reduce([workEvent("TaskCreated", ["task_id": "7", "task_subject": "echo task", "task_description": "d"]),
                                  workEvent("TaskCreated", ["task_id": "7", "task_subject": "echo task", "task_description": "d"])])
        check("TaskCreated upserts once", accelerated.tasks.map(\.id) == ["7"] && accelerated.tasks[0].state == .pending)
        let finished = reduce(events + [update("1", ["status": "in_progress"]),
                                        workEvent("TaskCompleted", ["task_id": "1", "task_subject": "alpha task", "task_description": "d"])])
        check("TaskCompleted marks the task done without losing the others",
              finished.tasks.map(\.state) == [.completed, .pending, .pending])

        let todos: [String: Any] = ["todos": [["content": "one", "activeForm": "doing one", "status": "in_progress"],
                                              ["content": "two", "activeForm": "doing two", "status": "pending"],
                                              ["content": "three", "activeForm": "doing three", "status": "completed"]]]
        let replaced = reduce(events + [post("TodoWrite", todos, ["newTodos": todos["todos"]!, "oldTodos": []])])
        check("a TodoWrite call replaces the whole list",
              replaced.tasks.map(\.subject) == ["one", "two", "three"]
              && replaced.tasks.map(\.state) == [.inProgress, .pending, .completed]
              && replaced.taskSummary == "1 done, 1 in progress, 1 open", "\(replaced.tasks.map(\.subject))")
    }

    private static func checkWorkSubagents() {
        let fgInput = agentInput("fg echo", model: "haiku", effort: "low")
        let launch = pre("Agent", fgInput, useId: "call-1")
        let started = workEvent("SubagentStart", ["agent_id": "a-fg", "agent_type": "general-purpose"])
        let done = post("Agent", fgInput, ["agentId": "a-fg", "agentType": "general-purpose", "status": "completed",
                                           "resolvedModel": "cc/claude-haiku-4-5-20251001", "prompt": promptSecretText], useId: "call-1")
        let one = reduce([launch, started, done])
        check("an Agent call plus its start and stop gives one finished run",
              one.subagents.count == 1 && one.subagents[0].agentId == "a-fg" && !one.subagents[0].isRunning)
        check("the row reads type, description, model and effort",
              one.subagents[0].title == "general-purpose (fg echo)" && one.subagents[0].badge == "Haiku · Low",
              "\(one.subagents[0].title) \(String(describing: one.subagents[0].badge))")
        check("the subagent prompt is never stored",
              !"\(one.subagents)".contains("Never shown"))

        let stopped = reduce([launch, started, workEvent("SubagentStop", ["agent_id": "a-fg", "agent_type": "general-purpose"])])
        check("SubagentStop ends a run that has no Agent post yet", stopped.subagents.count == 1 && !stopped.subagents[0].isRunning)

        // Two runs of the same type start together, so the first SubagentStart takes the first pending call.
        let inputA = agentInput("probe A"), inputB = agentInput("probe B")
        let pair: [HookEvent] = [
            pre("Agent", inputA, useId: "call-a"),
            pre("Agent", inputB, useId: "call-b"),
            workEvent("SubagentStart", ["agent_id": "a-one", "agent_type": "general-purpose"]),
            workEvent("SubagentStart", ["agent_id": "a-two", "agent_type": "general-purpose"]),
        ]
        let guessed = reduce(pair)
        check("two same-type starts take the pending calls first in, first out",
              guessed.subagents.map(\.agentId) == ["a-one", "a-two"], "\(guessed.subagents.map { $0.agentId ?? "nil" })")
        // The posts arrive the other way round, which is what really happened.
        let corrected = reduce(pair + [
            post("Agent", inputB, ["agentId": "a-one", "status": "completed", "resolvedModel": "claude-combo-sonnet-5-5"], useId: "call-b"),
            post("Agent", inputA, ["agentId": "a-two", "status": "completed", "resolvedModel": "claude-combo-sonnet-5-5"], useId: "call-a"),
        ])
        check("each Agent post corrects the guess by its tool use id",
              corrected.subagents.map { "\($0.description ?? "")=\($0.agentId ?? "nil")" } == ["probe A=a-two", "probe B=a-one"],
              "\(corrected.subagents.map { "\($0.description ?? "")=\($0.agentId ?? "nil")" })")
        check("a resolved model fills a row that named none", corrected.subagents.allSatisfy { $0.model == "Sonnet 5.5" })

        // A background launch posts at once, before SubagentStart arrives.
        let bgInput = agentInput("bg probe", background: true)
        let background = reduce([
            pre("Agent", bgInput, useId: "call-bg"),
            post("Agent", bgInput, ["agentId": "a-bg", "status": "async_launched", "resolvedModel": "cc/claude-opus-5-5"], useId: "call-bg"),
            workEvent("SubagentStart", ["agent_id": "a-bg", "agent_type": "general-purpose"]),
            pre("Bash", ["command": "rtk git status", "description": "Show the tree"], agent: ("a-bg", "general-purpose")),
        ])
        check("a background post before the start still names one running run",
              background.subagents.count == 1 && background.subagents[0].agentId == "a-bg"
              && background.subagents[0].background && background.subagents[0].isRunning)
        check("a tool call inside the subagent becomes its latest command",
              background.subagents[0].lastCommand == "$ rtk git status", "\(String(describing: background.subagents[0].lastCommand))")
        let ended = reduce([
            pre("Agent", bgInput, useId: "call-bg"),
            post("Agent", bgInput, ["agentId": "a-bg", "status": "async_launched", "resolvedModel": "cc/claude-opus-5-5"], useId: "call-bg"),
            workEvent("SubagentStop", ["agent_id": "a-bg", "agent_type": "general-purpose"]),
        ])
        check("SubagentStop ends a background run the post already launched", ended.subagents.count == 1 && !ended.subagents[0].isRunning)

        let adopted = reduce([pre("Read", ["file_path": "/work/app/main.swift"], agent: ("a-late", "Explore"))])
        check("a tool call from a run this app never saw start still shows one row",
              adopted.subagents.map(\.type) == ["Explore"] && adopted.subagents[0].lastCommand == "Read /work/app/main.swift")

        let activity = reduce([pre("Bash", ["command": "swift build", "description": "Build the app"]),
                               pre("Agent", fgInput, useId: "call-1")])
        check("the activity line is the main thread's latest tool description, not the Agent call's",
              activity.activity == "Build the app")
        check("a tool with no description falls back to its name", reduce([pre("ToolSearch", ["query": "select:Read"])]).activity == "ToolSearch")
        check("Stop clears the activity line", reduce([pre("Bash", ["command": "ls", "description": "List"]), workEvent("Stop", [:])]).activity == nil)
    }

    private static func checkWorkRetention() {
        let fgInput = agentInput("fg echo", model: "haiku")
        let base: [HookEvent] = [
            pre("Agent", fgInput, useId: "call-1"),
            workEvent("SubagentStart", ["agent_id": "a-done", "agent_type": "general-purpose"]),
            post("Agent", fgInput, ["agentId": "a-done", "status": "completed", "resolvedModel": "cc/claude-haiku-4-5-20251001"], useId: "call-1"),
            pre("Agent", agentInput("bg probe", background: true), useId: "call-2"),
            workEvent("SubagentStart", ["agent_id": "a-live", "agent_type": "general-purpose"]),
        ]
        let kept = reduce(base)
        check("a finished and a running run both stay on the card", kept.subagents.count == 2 && kept.runningSubagents == 1)

        let handback = workEvent("UserPromptSubmit", ["prompt": "<agent-message from=\"a-done\">\n[Subagent hand-back] The report text.\n</agent-message>"])
        let afterHandback = reduce(base + [handback])
        check("an injected hand-back keeps the finished run and the activity line", afterHandback.subagents.count == 2)
        check("a hand-back prompt is not a user prompt", !PromptText.isUserPrompt("<agent-message from=\"a1\">\nreport\n</agent-message>"))
        check("a typed prompt is a user prompt", PromptText.isUserPrompt("fix the card"))

        let afterPrompt = reduce(base + [workEvent("UserPromptSubmit", ["prompt": "now do the next thing"])])
        check("a real prompt drops the finished runs and keeps the running one",
              afterPrompt.subagents.map(\.agentId) == ["a-live"], "\(afterPrompt.subagents.map { $0.agentId ?? "nil" })")
        check("a real prompt clears the activity line",
              reduce([pre("Bash", ["command": "ls", "description": "List"]), workEvent("UserPromptSubmit", ["prompt": "go"])]).activity == nil)
        check("SessionStart empties the whole reducer", reduce(base + [workEvent("SessionStart", ["source": "startup"])]).isEmpty)

        let withTask = base + [workEvent("TaskCreated", ["task_id": "1", "task_subject": "alpha task"])]
        for source in ["compact", "resume"] {
            let kept = reduce(withTask + [workEvent("SessionStart", ["source": source])])
            check("SessionStart from \(source) keeps the tasks and subagents", kept.tasks.count == 1 && kept.subagents.count == 2)
        }
        check("SessionStart from clear empties the reducer", reduce(withTask + [workEvent("SessionStart", ["source": "clear"])]).isEmpty)
        check("SessionStart with no source empties the reducer", reduce(withTask + [workEvent("SessionStart", [:])]).isEmpty)

        // An interrupted foreground run never sends SubagentStop.
        let interrupted = base + [pre("Agent", agentInput("fg probe"), useId: "call-3"),
                                  workEvent("SubagentStart", ["agent_id": "a-fg", "agent_type": "general-purpose"])]
        let started = Date().addingTimeInterval(-60), stoppedAt = Date()
        for name in ["Stop", "StopFailure"] {
            var work = reduce(interrupted, at: started)
            work.apply(workEvent(name, ["error": "rate_limit"]), at: stoppedAt)
            let fg = work.subagents.first { $0.agentId == "a-fg" }
            check("\(name) ends a foreground run that never stopped", fg?.endedAt == stoppedAt, "\(String(describing: fg?.endedAt))")
            check("\(name) keeps a background run running", work.subagents.first { $0.agentId == "a-live" }?.isRunning == true)
        }
        check("SessionEnd ends every running run",
              reduce(interrupted + [workEvent("SessionEnd", ["reason": "other"])]).runningSubagents == 0)
    }

    private static func checkWorkCaps() {
        var events: [HookEvent] = []
        for index in 1...60 {
            let subject = "task \(index)"
            events.append(post("TaskCreate", ["subject": subject, "activeForm": "doing \(index)"],
                               ["task": ["id": "\(index)", "subject": subject]], useId: "tc-\(index)"))
        }
        let tasks = reduce(events)
        check("the task list caps at 50, keeping the newest",
              tasks.tasks.count == SessionWork.maxTasks && tasks.tasks.first?.id == "11" && tasks.tasks.last?.id == "60",
              "\(tasks.tasks.count)")

        var runs: [HookEvent] = []
        for index in 1...30 {
            runs.append(pre("Agent", agentInput("probe \(index)"), useId: "call-\(index)"))
            runs.append(workEvent("SubagentStart", ["agent_id": "a-\(index)", "agent_type": "general-purpose"]))
            if index <= 25 { runs.append(workEvent("SubagentStop", ["agent_id": "a-\(index)", "agent_type": "general-purpose"])) }
        }
        let capped = reduce(runs)
        check("the subagent list caps at 20 and drops finished runs first",
              capped.subagents.count == SessionWork.maxSubagents && capped.runningSubagents == 5,
              "\(capped.subagents.count) running \(capped.runningSubagents)")

        let long = String(repeating: "wide ", count: 80)
        let wide = reduce([post("TaskCreate", ["subject": long], ["task": ["id": "1", "subject": long]]),
                           pre("Agent", agentInput(long), useId: "call-long"),
                           pre("Bash", ["command": long, "description": long])])
        check("task subjects, descriptions, commands and the activity line are all capped",
              [wide.tasks[0].subject.count, wide.subagents[0].description?.count ?? 0, wide.activity?.count ?? 0]
                .allSatisfy { $0 == SessionWork.maxText }, "\(wide.tasks[0].subject.count)")

        let numeric = reduce([post("TaskCreate", ["subject": "numbered"], ["task": ["id": 4, "subject": "numbered"]])])
        check("a numeric task id still names the task", numeric.tasks.map(\.id) == ["4"])
        check("a task post with no id is dropped", reduce([post("TaskCreate", ["subject": "x"], ["task": ["subject": "x"]])]).tasks.isEmpty)
    }

    private static func checkWorkFormatting() {
        let models = [("cc/claude-haiku-4-5-20251001", "Haiku 4.5"), ("claude-combo-sonnet-5-5", "Sonnet 5.5"),
                      ("cc/claude-opus-5-5", "Opus 5.5"), ("haiku", "Haiku"), ("fable", "Fable")]
        for (raw, expected) in models {
            check("model \(raw) reads \(expected)", ModelName.short(raw) == expected, "\(String(describing: ModelName.short(raw)))")
        }
        check("a model id with no name reads nil", ModelName.short("4-5") == nil && ModelName.short("") == nil)

        let now = Date()
        let elapsed = [(33.0, "33s"), (995.0, "16m 35s"), (3725.0, "1h 02m"), (-5.0, "0s")]
        for (seconds, expected) in elapsed {
            check("\(Int(seconds))s elapsed reads \(expected)", WorkElapsed.text(since: now, until: now.addingTimeInterval(seconds)) == expected,
                  "\(WorkElapsed.text(since: now, until: now.addingTimeInterval(seconds)))")
        }
        var run = SubagentRun(agentId: "a1", type: "Explore", description: "Find the card", startedAt: now.addingTimeInterval(-33))
        check("a running row reads Running and its elapsed time", run.stateLine(now: now) == "Running · 33s")
        run.endedAt = now
        check("a finished row reads Done", run.stateLine(now: now) == "Done · 33s")
        check("a run with no description shows only its type", SubagentRun(type: "Explore", startedAt: now).title == "Explore")
    }

    private static func checkWorkOnTable() {
        var table = SessionTable()
        func send(_ event: HookEvent, at: Date = Date()) {
            table.apply(HookRequest(source: HookSource(pane: "%3", host: remoteHost), event: event, receivedAt: at))
        }
        send(workEvent("UserPromptSubmit", ["prompt": "build the card"]))
        send(pre("Agent", agentInput("fg echo", model: "haiku"), useId: "call-1"))
        send(workEvent("SubagentStart", ["agent_id": "a-fg", "agent_type": "general-purpose"]))
        let key = SessionKey(host: remoteHost, sessionId: workSession)
        check("the table feeds the reducer", table.records[key]?.work.subagents.count == 1)
        check("a SubagentStart leaves the phase alone", table.records[key]?.phase == .working)

        send(workEvent("Stop", ["last_assistant_message": "done"]))
        check("the session reads done after Stop", table.records[key]?.phase.isDone == true)
        send(pre("Bash", ["command": "ls", "description": "List"], agent: ("a-fg", "general-purpose")))
        check("a background subagent's tool call does not pull a done session back to working",
              table.records[key]?.phase.isDone == true && table.records[key]?.work.subagents[0].lastCommand == "$ ls")

        send(workEvent("UserPromptSubmit", ["prompt": "<agent-message from=\"a-fg\">\nreport\n</agent-message>"]))
        check("a hand-back keeps the card's last typed prompt", table.records[key]?.lastPrompt == "build the card")

        let card = SessionCard(row: .hookOnly(table.records[key]!), hostLabels: [:])
        check("the card carries the session's work", card.work.subagents.count == 1 && card.work.subagents[0].title == "general-purpose (fg echo)")
    }

    static func checkWorkArchive(_ engine: Engine) async {
        let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
        let key = SessionKey(host: remoteHost, sessionId: workSession)
        store.apply(workRequest(workEvent("UserPromptSubmit", ["prompt": "first turn"])))
        store.apply(workRequest(workEvent("Stop", ["last_assistant_message": "done"])))
        store.archive(key)
        check("the finished card archives", store.archivedCount == 1 && !store.cards.contains { $0.sessionKey == key })
        store.apply(workRequest(workEvent("UserPromptSubmit", ["prompt": "<agent-message from=\"a-fg\">\nreport\n</agent-message>"])))
        check("a hand-back does not unarchive the card", store.archivedCount == 1)
        store.apply(workRequest(workEvent("UserPromptSubmit", ["prompt": "second turn"])))
        check("a typed prompt brings the card back", store.archivedCount == 0 && store.cards.contains { $0.sessionKey == key })
    }

    static func checkWorkBackgroundStop() {
        let key = SessionKey(host: remoteHost, sessionId: workSession)
        let background = agentInput("bg sweep", background: true)
        let launch = [
            workEvent("UserPromptSubmit", ["prompt": "run one background agent and wait for it"]),
            pre("Agent", background, useId: "call-bg"),
            workEvent("SubagentStart", ["agent_id": "a-bg", "agent_type": "general-purpose"]),
            post("Agent", background, ["agentId": "a-bg", "status": "async_launched"], useId: "call-bg"),
            workEvent("Stop", ["last_assistant_message": "Waiting for the agent.",
                               "background_tasks": [["id": "a-bg", "type": "subagent", "status": "running", "agent_type": "general-purpose"]]]),
        ]
        let subagentStop = workEvent("SubagentStop", ["agent_id": "a-bg", "agent_type": "general-purpose"])
        let handBack = workEvent("UserPromptSubmit", ["prompt": "<agent-message from=\"a-bg\">\n[Subagent hand-back]\nreport\n</agent-message>"])
        let finish = workEvent("Stop", ["last_assistant_message": "The agent finished.", "background_tasks": []])

        func run(_ events: [HookEvent]) -> (status: CardStatus?, glyph: IndicatorState, finished: Int) {
            let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
            var finished = 0
            store.onAttention = { if $0 == .raised(.finished, key) { finished += 1 } }
            events.forEach { store.apply(workRequest($0)) }
            return (store.cards.first { $0.sessionKey == key }?.status, MenuBarLook.make(cards: store.cards, state: .idle).glyph, finished)
        }

        let waiting = run(launch)
        check("a Stop while a background subagent runs leaves the card working", waiting.status == .working, "\(waiting)")
        check("a Stop while a background subagent runs leaves the menu bar working", waiting.glyph == .working, "\(waiting)")
        check("a Stop while a background subagent runs fires no Finished", waiting.finished == 0, "\(waiting)")

        let quiet = run(launch + [subagentStop])
        check("the subagent ending with no new turn shows done without a Finished", quiet.status == .done && quiet.finished == 0, "\(quiet)")

        for (order, tail) in [("SubagentStop first", [subagentStop, handBack]), ("hand-back first", [handBack, subagentStop])] {
            let done = run(launch + tail + [finish])
            check("the hand-back turn's Stop fires Finished once, \(order)", done.finished == 1 && done.status == .done, "\(done)")
        }

        let foreground = agentInput("fg echo")
        let direct = run([
            workEvent("UserPromptSubmit", ["prompt": "run one agent"]),
            pre("Agent", foreground, useId: "call-fg"),
            workEvent("SubagentStart", ["agent_id": "a-fg", "agent_type": "general-purpose"]),
            workEvent("SubagentStop", ["agent_id": "a-fg", "agent_type": "general-purpose"]),
            post("Agent", foreground, ["agentId": "a-fg", "status": "completed"], useId: "call-fg"),
            workEvent("UserPromptSubmit", ["prompt": "<agent-message from=\"a-fg\">\n[Subagent hand-back]\nreport\n</agent-message>"]),
            workEvent("Stop", ["last_assistant_message": "The agent finished.", "background_tasks": []]),
        ])
        check("a foreground Agent turn fires Finished once at its Stop", direct.finished == 1 && direct.status == .done, "\(direct)")

        let listed = run(launch)
        check("a Stop that still lists the background subagent keeps the card working", listed.status == .working && listed.finished == 0, "\(listed)")

        // The hand-back turn's Stop is the only place a lost SubagentStop can be recovered.
        let lost = run(launch + [handBack, finish])
        check("a Stop whose background list is empty ends a run whose SubagentStop was lost",
              lost.status == .done && lost.finished == 1, "\(lost)")

        let unfenced = run([
            workEvent("UserPromptSubmit", ["prompt": "run one background agent and wait for it"]),
            pre("Agent", background, useId: "call-bg"),
            workEvent("SubagentStart", ["agent_id": "a-bg", "agent_type": "general-purpose"]),
            post("Agent", background, ["agentId": "a-bg", "status": "async_launched"], useId: "call-bg"),
            workEvent("Stop", ["last_assistant_message": "Waiting for the agent."]),
        ])
        check("a Stop without a background list keeps the background run running",
              unfenced.status == .working && unfenced.finished == 0, "\(unfenced)")
    }

    /// SubagentStart is asynchronous, so a Stop can arrive before it. The Stop's list names the subagent, but the run has no id to match yet.
    static func checkWorkBackgroundStopRace() {
        let key = SessionKey(host: remoteHost, sessionId: workSession)
        let background = agentInput("bg sweep", background: true)
        let agentId = "a-bg"

        let launch = [
            workEvent("UserPromptSubmit", ["prompt": "run one background agent and wait for it"]),
            pre("Agent", background, useId: "call-bg"),
            post("Agent", background, ["status": "async_launched"], useId: "call-bg"),
            workEvent("Stop", ["last_assistant_message": "Waiting for the agent.",
                               "background_tasks": [["id": agentId, "type": "subagent", "status": "running", "agent_type": "general-purpose"]]]),
        ]
        let start = workEvent("SubagentStart", ["agent_id": agentId, "agent_type": "general-purpose"])
        let stop = workEvent("SubagentStop", ["agent_id": agentId, "agent_type": "general-purpose"])
        let handBack = workEvent("UserPromptSubmit", ["prompt": "<agent-message from=\"a-bg\">\n[Subagent hand-back]\nreport\n</agent-message>"])
        let finish = workEvent("Stop", ["last_assistant_message": "The agent finished.", "background_tasks": []])

        func run(_ events: [HookEvent]) -> (status: CardStatus?, glyph: IndicatorState, finished: Int) {
            let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
            var finished = 0
            store.onAttention = { if $0 == .raised(.finished, key) { finished += 1 } }
            events.forEach { store.apply(workRequest($0)) }
            return (store.cards.first { $0.sessionKey == key }?.status, MenuBarLook.make(cards: store.cards, state: .idle).glyph, finished)
        }

        let early = run(launch)
        check("a Stop before SubagentStart keeps the card working while its listed subagent runs", early.status == .working, "\(early)")
        check("a Stop before SubagentStart keeps the menu bar working", early.glyph == .working, "\(early)")
        check("a Stop before SubagentStart fires no Finished", early.finished == 0, "\(early)")

        let done = run(launch + [start, stop, handBack, finish])
        check("a late SubagentStart links to the still-running run and the hand-back Stop fires Finished once",
              done.status == .done && done.finished == 1, "\(done)")
    }

    static func checkFinishedTurnOrigin() {
        let key = SessionKey(host: remoteHost, sessionId: workSession)
        let notification = """
        <task-notification>
        <task-id>b1</task-id>
        <status>completed</status>
        <summary>Background command finished</summary>
        </task-notification>
        """
        let reminder = "<system-reminder>Plan mode is active.</system-reminder>"
        let handBack = "<agent-message from=\"a-bg\">\n[Subagent hand-back]\nreport\n</agent-message>"

        func run(_ prompt: String) -> (status: CardStatus?, finished: Int) {
            let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
            var finished = 0
            store.onAttention = { if $0 == .raised(.finished, key) { finished += 1 } }
            store.apply(workRequest(workEvent("UserPromptSubmit", ["prompt": prompt])))
            store.apply(workRequest(workEvent("Stop", ["last_assistant_message": "Done."])))
            return (store.cards.first { $0.sessionKey == key }?.status, finished)
        }

        let typed = run("Fix the retry in sync.swift")
        check("a turn that starts with a typed prompt fires Finished once", typed.finished == 1 && typed.status == .done, "\(typed)")

        let system = run(notification)
        check("a turn that starts with a task notification fires no Finished", system.finished == 0, "\(system)")
        check("a task-notification turn still finishes its card", system.status == .done, "\(system)")

        let reminded = run(reminder)
        check("a turn that starts with a system reminder fires no Finished", reminded.finished == 0, "\(reminded)")

        let handedBack = run(handBack)
        check("a turn that starts with a subagent hand-back fires Finished once", handedBack.finished == 1 && handedBack.status == .done, "\(handedBack)")
    }

    /// The shape is the real capture of `run_in_background` Bash on Claude Code 2.1.332: a running `type: "shell"`
    /// entry at the first Stop, then a `<task-notification>` turn whose Stop lists nothing.
    static func checkWorkBackgroundShell() {
        let key = SessionKey(host: remoteHost, sessionId: workSession)
        let bash: [String: Any] = ["command": "sleep 15; echo BG-DONE-4711", "description": "Sleep then print",
                                   "run_in_background": true]
        let notification = """
        <task-notification>
        <task-id>bt1</task-id>
        <status>completed</status>
        <summary>Background command "Sleep then print" completed (exit code 0)</summary>
        </task-notification>
        """
        let launch = [
            workEvent("UserPromptSubmit", ["prompt": "run the sleep in the background and end your turn"]),
            pre("Bash", bash, useId: "call-bg-bash"),
            post("Bash", bash, ["stdout": "", "backgroundTaskId": "bt1"], useId: "call-bg-bash"),
            workEvent("Stop", ["last_assistant_message": "Started it.",
                               "background_tasks": [["id": "bt1", "type": "shell", "status": "running",
                                                     "description": "Sleep then print",
                                                     "command": "sleep 15; echo BG-DONE-4711"]]]),
        ]
        let reporting = [
            workEvent("UserPromptSubmit", ["prompt": notification]),
            pre("Read", ["file_path": "/work/tasks/bt1.output"], useId: "call-read"),
            post("Read", ["file_path": "/work/tasks/bt1.output"], ["content": "BG-DONE-4711"], useId: "call-read"),
        ]
        let finish = workEvent("Stop", ["last_assistant_message": "It printed BG-DONE-4711.", "background_tasks": []])

        func run(_ events: [HookEvent]) -> (status: CardStatus?, glyph: IndicatorState, finished: Int) {
            let store = SessionStore(engine: Engine(path: "/nonexistent/engine"))
            var finished = 0
            store.onAttention = { if $0 == .raised(.finished, key) { finished += 1 } }
            events.forEach { store.apply(workRequest($0)) }
            return (store.cards.first { $0.sessionKey == key }?.status,
                    MenuBarLook.make(cards: store.cards, state: .idle).glyph, finished)
        }

        let waiting = run(launch)
        check("a Stop beside a running background Bash job leaves the card working", waiting.status == .working, "\(waiting)")
        check("a Stop beside a running background Bash job leaves the menu bar working", waiting.glyph == .working, "\(waiting)")
        check("a Stop beside a running background Bash job fires no Finished", waiting.finished == 0, "\(waiting)")

        let reported = run(launch + reporting + [finish])
        check("the task-notification turn's Stop fires Finished once", reported.finished == 1, "\(reported)")
        check("the task-notification turn's Stop leaves the card done", reported.status == .done, "\(reported)")

        let unprompted = run([workEvent("UserPromptSubmit", ["prompt": notification]), finish])
        check("a task-notification turn with no deferred finish stays silent",
              unprompted.finished == 0 && unprompted.status == .done, "\(unprompted)")

        let secondJob = [
            workEvent("UserPromptSubmit", ["prompt": notification]),
            pre("Bash", bash, useId: "call-bg2"),
            post("Bash", bash, ["backgroundTaskId": "bt2"], useId: "call-bg2"),
            workEvent("Stop", ["background_tasks": [["id": "bt2", "type": "shell", "status": "running"]]]),
        ]
        let held = run(launch + secondJob)
        check("a reporting turn that starts another job keeps the card working",
              held.status == .working && held.finished == 0, "\(held)")
        let closed = run(launch + secondJob + [workEvent("UserPromptSubmit", ["prompt": notification]), finish])
        check("the chain fires Finished once when the last job reports",
              closed.finished == 1 && closed.status == .done, "\(closed)")
    }

    /// A working card always shows its boxes. A finished one shows them only once the card is expanded.
    static func checkWorkCard(_ engine: Engine) async {
        let store = await loadedStore(engine)
        let todos: [String: Any] = ["todos": [["content": "one", "activeForm": "doing one", "status": "in_progress"]]]
        for (session, pane) in [(workSession, "%3"), ("wk2", "%0")] {
            store.apply(workRequest(renamed(workEvent("UserPromptSubmit", ["prompt": "go"]), session: session), pane: pane))
            store.apply(workRequest(renamed(post("TodoWrite", todos, ["newTodos": todos["todos"]!, "oldTodos": []]), session: session), pane: pane))
            store.apply(workRequest(renamed(pre("Bash", ["command": "ls", "description": "List the sources"]), session: session), pane: pane))
        }
        store.apply(workRequest(renamed(workEvent("Stop", ["last_assistant_message": "finished"]), session: "wk2"), pane: "%0"))
        store.resetForOpen()
        guard let busy = store.filtered.first(where: { $0.sessionKey?.sessionId == workSession }),
              let done = store.filtered.first(where: { $0.sessionKey?.sessionId == "wk2" }) else {
            check("the work card fixture has a working and a finished card", false, "\(store.filtered.map(\.id))")
            return
        }
        check("the two fixture cards read working and done", busy.status == .working && done.status == .done, "\(busy.status) \(done.status)")

        let frames = FrameLog()
        let (window, hosting) = PanelRender.host(store, frames: frames)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func settle() async {
            for _ in 0..<3 {
                hosting.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
        await settle()
        check("a working card shows its tasks and subagents boxes and its activity line",
              frames.frames["tasks:\(busy.id)"] != nil && frames.frames["activity:\(busy.id)"] != nil)
        check("a finished card hides them until it is expanded", frames.frames["tasks:\(done.id)"] == nil)
        store.toggleExpanded(done.id)
        await settle()
        check("expanding a finished card shows its tasks box", frames.frames["tasks:\(done.id)"] != nil)
        check("a finished card never shows the activity line", frames.frames["activity:\(done.id)"] == nil)
    }

    private static func renamed(_ event: HookEvent, session: String) -> HookEvent {
        HookEvent(sessionId: session, cwd: event.cwd, transcriptPath: event.transcriptPath,
                  permissionMode: event.permissionMode, effort: event.effort, agent: event.agent,
                  backgroundTasks: event.backgroundTasks, kind: event.kind)
    }

    static func workRequest(_ event: HookEvent, pane: String = "%3", at: Date = Date()) -> HookRequest {
        HookRequest(source: HookSource(pane: pane, host: remoteHost), event: event, receivedAt: at)
    }

    /// A working card with a task list and two subagents, plus the same session finished and expanded.
    static func renderWork(prefix: String, engine: Engine) async {
        func ago(_ seconds: Double) -> Date { Date().addingTimeInterval(-seconds) }
        let busyInput: [String: Any] = ["description": "Build S2.9 tasks and subagents", "prompt": "brief",
                                        "subagent_type": "poteto-agent", "run_in_background": true, "model": "sonnet", "effort": "medium"]
        let fixInput: [String: Any] = ["description": "Fix the table header and nested scroll", "prompt": "brief",
                                       "subagent_type": "poteto-agent", "run_in_background": true, "model": "opus", "effort": "xhigh"]
        let todos: [String: Any] = ["todos": [
            ["content": "Fix table header cells not filling row height", "activeForm": "fixing the header", "status": "in_progress"],
            ["content": "S2.9 verify live with the stub and first-sound timing", "activeForm": "verifying", "status": "pending"],
            ["content": "S2.9 docs, deslop, selftest, commit", "activeForm": "writing docs", "status": "pending"],
            ["content": "Use one scroller: drop the reply box's inner scroll", "activeForm": "dropping the scroll", "status": "pending"],
            ["content": "S2.9 implement the subagent rows", "activeForm": "implementing rows", "status": "completed"],
        ]]
        func events(done: Bool) -> [HookRequest] {
            var list: [HookRequest] = [
                workRequest(workEvent("UserPromptSubmit", ["prompt": "and also in the panel i don't like two scrollers"]), at: ago(1_010)),
                workRequest(post("TodoWrite", todos, ["newTodos": todos["todos"]!, "oldTodos": []]), at: ago(1_005)),
                workRequest(pre("Agent", busyInput, useId: "call-1"), at: ago(995)),
                workRequest(workEvent("SubagentStart", ["agent_id": "a-one", "agent_type": "poteto-agent"]), at: ago(995)),
                workRequest(post("Agent", busyInput, ["agentId": "a-one", "status": "async_launched",
                                                      "resolvedModel": "claude-combo-sonnet-5-5"], useId: "call-1"), at: ago(994)),
                workRequest(workEvent("SubagentStop", ["agent_id": "a-one", "agent_type": "poteto-agent"]), at: ago(10)),
                workRequest(pre("Agent", fixInput, useId: "call-2"), at: ago(33)),
                workRequest(workEvent("SubagentStart", ["agent_id": "a-two", "agent_type": "poteto-agent"]), at: ago(33)),
                workRequest(post("Agent", fixInput, ["agentId": "a-two", "status": "async_launched",
                                                     "resolvedModel": "cc/claude-opus-5-5"], useId: "call-2"), at: ago(32)),
                workRequest(pre("Bash", ["command": "sed -n 200,290p app/Sources/VibeJump/PanelView.swift",
                                         "description": "Read the card view"], agent: ("a-two", "poteto-agent")), at: ago(6)),
                workRequest(pre("Bash", ["command": "swift build -c release", "description": "Run the OmniRoute stub on port 37098"]), at: ago(4)),
            ]
            if done {
                list.append(workRequest(workEvent("Stop", ["last_assistant_message": "**Done.** The card now shows its tasks and its subagents.\n\n- the reducer caps every list\n- the rows tick while the panel is open"]), at: ago(2)))
            }
            return list
        }
        for (name, done, expanded) in [("work-busy", false, false), ("work-done", true, true)] {
            let store = await loadedStore(engine)
            events(done: done).forEach { store.apply($0) }
            store.resetForOpen()
            if expanded, let card = store.filtered.first(where: { $0.sessionKey?.sessionId == workSession }) {
                store.toggleExpanded(card.id)
            }
            for dark in [false, true] {
                guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
                let file = "\(prefix)-\(name)\(dark ? "-dark" : "").png"
                try? data.write(to: URL(fileURLWithPath: file))
                print("wrote \(file) \(Int(size.width))x\(Int(size.height))")
            }
        }
    }
}
