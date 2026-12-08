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

        func stepper(session: String, cwd: String, transcript: String) -> (String, [String: Any]) -> [String: Any] {
            { name, extra in bridgeBody(name, session: session, cwd: cwd, transcript: transcript, extra) }
        }
        let compactStep = stepper(session: compactSession, cwd: compactCwd, transcript: compactTranscript)
        let bashStep = stepper(session: bashSession, cwd: projectCwd, transcript: projectTranscript)
        let agentStep = stepper(session: agentSession, cwd: projectCwd, transcript: projectTranscript)
        let taskStep = stepper(session: taskSession, cwd: projectCwd, transcript: projectTranscript)

        let bashCommand = "sleep 15; echo BG-DONE-4711"
        let bashInput: [String: Any] = ["command": bashCommand, "description": "Sleep then print", "run_in_background": true]
        let notification = "<task-notification>\n<task-id>bt1</task-id>\n<status>completed</status>\n<summary>Background command \"Sleep then print\" completed (exit code 0)</summary>\n</task-notification>"
        let agentInput: [String: Any] = ["description": "fg echo", "subagent_type": "general-purpose"]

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
