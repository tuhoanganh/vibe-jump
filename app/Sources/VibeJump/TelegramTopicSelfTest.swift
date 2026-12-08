import Foundation

private final class TopicTransportRecorder: TopicTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TopicOp] = []

    func send(_ op: TopicOp, completion: @escaping @Sendable (TelegramResult) -> Void) {
        lock.withLock { recorded.append(op) }
    }

    func take() -> [TopicOp] {
        lock.withLock {
            defer { recorded = [] }
            return recorded
        }
    }
}

private final class TopicLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) { lock.withLock { lines.append(line) } }

    var all: [String] { lock.withLock { lines } }
}

extension SelfTest {
    static func checkTelegramTopics() {
        checkTopicNaming()
        checkTopicPlan()
        checkTopicStatusText()
        checkTopicStatusPlan()
        checkTopicPersistence()
        checkTopicLifecycle()
        checkTopicStatusBridge()
        checkTopicStatusMerge()
        checkTopicCrashWindow()
        checkTopicDropAndGate()
    }

    private static func topicDir(_ name: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vj-selftest-topic-\(name)-\(UUID().uuidString.prefix(6))")
    }

    private static func hook(_ store: SessionStore, _ sessionId: String, cwd: String, kind: HookEventKind) {
        let event = HookEvent(sessionId: sessionId, cwd: cwd, transcriptPath: "/tmp/\(sessionId).jsonl",
                              permissionMode: nil, kind: kind)
        store.apply(HookRequest(source: HookSource(iterm: "test-iterm"), event: event, receivedAt: Date()))
    }

    private static func fields(_ call: TelegramCall) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: call.body)) as? [String: Any] ?? [:]
    }

    private static func number(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }

    private static func checkTopicNaming() {
        check("a topic title joins folder and session prefix",
              TopicNaming.title(cwd: "/Users/x/proj", sessionId: "abcdef1234567890", custom: nil, listed: nil) == "proj · abcdef12")
        check("a custom name replaces the session prefix",
              TopicNaming.title(cwd: "/Users/x/proj", sessionId: "abcdef1234567890", custom: "My Session", listed: nil) == "proj · My Session")
        check("a custom name equal to the folder falls back to the session prefix",
              TopicNaming.title(cwd: "/Users/x/proj", sessionId: "abcdef1234567890", custom: "proj", listed: nil) == "proj · abcdef12")
        check("a listed name applies when there is no custom name",
              TopicNaming.title(cwd: "/Users/x/proj", sessionId: "abcdef1234567890", custom: nil, listed: "worker") == "proj · worker")
        check("a missing folder uses the session prefix alone",
              TopicNaming.title(cwd: "", sessionId: "abcdef1234567890", custom: nil, listed: nil) == "abcdef12")

        let long = String(repeating: "x", count: 200)
        let cut = TopicNaming.title(cwd: "/x/\(long)", sessionId: "abcdef12", custom: long, listed: nil)
        check("a topic title is cut to 128 code points", cut.unicodeScalars.count == 128, "\(cut.unicodeScalars.count)")

        let family = "👨‍👩‍👧‍👦"
        let emoji = TopicNaming.title(cwd: "/x/proj", sessionId: "abcdef12",
                                     custom: String(repeating: "b", count: 124) + family, listed: nil)
        check("a title with a multi-scalar emoji is cut by code points",
              emoji.unicodeScalars.count == 128 && emoji.hasPrefix("proj · "), "\(emoji.unicodeScalars.count)")
    }

    private static func checkTopicPlan() {
        let key = SessionKey(host: SessionKey.local, sessionId: "abcdef1234567890")
        var map = TopicMap()
        let open = TopicView(title: "proj · abcdef12", state: .open)

        let create = TopicPlan.diff(views: [key: open], map: map, inflight: [])
        check("an empty map plans one create",
              create == [.create(key, title: "proj · abcdef12", iconColor: TelegramTopicStyle.macIconColor)], "\(create)")
        check("a create in flight is not sent twice",
              TopicPlan.diff(views: [key: open], map: map,
                             inflight: [TopicOpKey(kind: .create, topic: key)]).isEmpty)

        let createFields = create.first?.calls(chatId: -100).first.map(fields) ?? [:]
        check("create names the topic and the bot's color",
              createFields["name"] as? String == "proj · abcdef12"
                && number(createFields["icon_color"]) == TelegramTopicStyle.macIconColor
                && number(createFields["chat_id"]) == -100)

        map[key] = TopicRecord(threadId: 7, title: "proj · abcdef12", state: .open,
                               updatedAt: Date(), statusMessageId: nil)
        check("a reconcile after create sends nothing", TopicPlan.diff(views: [key: open], map: map, inflight: []).isEmpty)

        let renamed = TopicView(title: "proj · Renamed", state: .open)
        let rename = TopicPlan.diff(views: [key: renamed], map: map, inflight: [])
        check("a title change plans one rename",
              rename == [.rename(key, threadId: 7, title: "proj · Renamed")], "\(rename)")
        check("a rename in flight is not sent twice",
              TopicPlan.diff(views: [key: renamed], map: map,
                             inflight: [TopicOpKey(kind: .rename, topic: key)]).isEmpty)
        let renameFields = rename.first?.calls(chatId: -100).first.map(fields) ?? [:]
        check("rename edits the thread by name",
              renameFields["name"] as? String == "proj · Renamed"
                && number(renameFields["message_thread_id"]) == 7)
        map[key]?.title = "proj · Renamed"

        let archived = TopicView(title: "proj · Renamed", state: .archived)
        let closeArchived = TopicPlan.diff(views: [key: archived], map: map, inflight: [])
        check("archive plans a silent close",
              closeArchived == [.close(key, threadId: 7, state: .archived)], "\(closeArchived)")
        let archiveCalls = closeArchived.first?.calls(chatId: -100) ?? []
        check("an archive close sends no message",
              archiveCalls.map(\.method) == ["closeForumTopic"], "\(archiveCalls.map(\.method))")

        let ended = TopicView(title: "proj · Renamed", state: .ended)
        let closeEnded = TopicPlan.diff(views: [key: ended], map: map, inflight: [])
        check("an end plans an announced close",
              closeEnded == [.close(key, threadId: 7, state: .ended)], "\(closeEnded)")
        let endCalls = closeEnded.first?.calls(chatId: -100) ?? []
        let endFields = endCalls.first.map(fields) ?? [:]
        check("an end posts Session ended silently and then closes",
              endCalls.map(\.method) == ["sendMessage", "closeForumTopic"]
                && endFields["text"] as? String == "Session ended"
                && endFields["disable_notification"] as? Bool == true,
              "\(endCalls.map(\.method))")

        var closed = map
        closed[key] = TopicRecord(threadId: 7, title: "proj · Renamed", state: .ended,
                                  updatedAt: Date(), statusMessageId: nil)
        let reopen = TopicPlan.diff(views: [key: renamed], map: closed, inflight: [])
        check("a closed topic plans one reopen", reopen == [.reopen(key, threadId: 7)], "\(reopen)")
        check("a reopen in flight is not sent twice",
              TopicPlan.diff(views: [key: renamed], map: closed,
                             inflight: [TopicOpKey(kind: .reopen, topic: key)]).isEmpty)
    }

    private static func checkTopicPersistence() {
        let dir = topicDir("store")
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SessionKey(host: SessionKey.local, sessionId: "abcdef1234567890")
        var map = TopicMap()
        map[key] = TopicRecord(threadId: 12, title: "proj · abcdef12", state: .open,
                               updatedAt: Date(timeIntervalSince1970: 1_800_000_000), statusMessageId: nil)
        try? TopicPersistence.save(map, to: dir)
        check("the topic map round-trips", TopicPersistence.load(from: dir) == map)
        let path = dir.appendingPathComponent(TopicPersistence.fileName)
        let mode = (try? FileManager.default.attributesOfItem(atPath: path.path))?[.posixPermissions] as? NSNumber
        check("the topic map is 0600", mode?.intValue == 0o600, "\(mode?.intValue ?? -1)")
        check("a missing topic map loads empty",
              TopicPersistence.load(from: dir.appendingPathComponent("absent")).records.isEmpty)
    }

    private static func checkTopicLifecycle() {
        let dir = topicDir("lifecycle")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = TopicTransportRecorder()
        let log = TopicLogRecorder()
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, log: { log.append($0) })
        bridge.start()
        check("an empty store plans nothing", recorder.take().isEmpty)

        let sid = "33f2544e-fb61-4cc9-811d-6f6f217ab16b"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        hook(store, sid, cwd: "/private/tmp/vj-s01-scratch", kind: .sessionStart(source: "startup"))
        bridge.handle(.live)
        let creates = recorder.take()
        check("a SessionStart plans one create",
              creates == [.create(key, title: "vj-s01-scratch · 33f2544e", iconColor: TelegramTopicStyle.macIconColor)],
              "\(creates)")
        check("the create is not logged before it is confirmed", log.all.isEmpty)
        bridge.finish(creates.first!, .ok(TelegramReply(threadId: 42)))
        check("a confirmed create records the thread", bridge.map[key]?.threadId == 42)
        check("a confirmed create is logged", log.all == ["tg topic create 33f2544e thread=42"], "\(log.all)")
        check("the map is persisted after a create", TopicPersistence.load(from: dir)[key]?.threadId == 42)
        let statusPosts = recorder.take()
        check("a confirmed create plans one status post",
              statusPosts == [.postStatus(key, threadId: 42, text: "starting")], "\(statusPosts)")
        bridge.finish(statusPosts.first!, .ok(TelegramReply(messageId: 99)))
        check("a confirmed status post records its message id",
              bridge.map[key]?.statusMessageId == 99 && bridge.map[key]?.statusText == "starting")
        let statusPins = recorder.take()
        check("a confirmed status post plans one pin",
              statusPins == [.pinStatus(key, messageId: 99)], "\(statusPins)")
        bridge.finish(statusPins.first!, .ok(TelegramReply()))
        bridge.reconcile()
        check("a reconcile after create sends nothing", recorder.take().isEmpty)
        bridge.reconcile()
        check("a second reconcile after create sends nothing", recorder.take().isEmpty)

        store.archive(key)
        bridge.handle(.archived)
        let closes = recorder.take()
        check("archive plans a silent close",
              closes == [.close(key, threadId: 42, state: .archived)], "\(closes)")
        bridge.finish(closes.first!, .ok(TelegramReply()))
        check("archive closes and is logged",
              bridge.map[key]?.state == .archived && log.all.last == "tg topic close 33f2544e thread=42")

        store.unarchiveAll()
        bridge.handle(.archived)
        let reopens = recorder.take()
        check("unarchive plans a reopen", reopens == [.reopen(key, threadId: 42)], "\(reopens)")
        bridge.finish(reopens.first!, .ok(TelegramReply()))
        check("unarchive opens and is logged",
              bridge.map[key]?.state == .open && log.all.last == "tg topic reopen 33f2544e thread=42")

        store.beginRename(.session(NameKey.hook(host: key.host, sessionId: sid)))
        store.renameDraft = "Renamed"
        store.commitRename()
        bridge.handle(.names)
        let renames = recorder.take()
        check("a panel rename plans one rename",
              renames == [.rename(key, threadId: 42, title: "vj-s01-scratch · Renamed")], "\(renames)")
        bridge.finish(renames.first!, .ok(TelegramReply()))
        check("a rename updates the map and the log",
              bridge.map[key]?.title == "vj-s01-scratch · Renamed" && log.all.last == "tg topic rename 33f2544e thread=42")

        hook(store, sid, cwd: "/private/tmp/vj-s01-scratch", kind: .sessionEnd(reason: "prompt_input_exit"))
        bridge.handle(.live)
        let ended = recorder.take()
        check("SessionEnd plans an announced close",
              ended == [.close(key, threadId: 42, state: .ended)], "\(ended)")
        bridge.finish(ended.first!, .ok(TelegramReply()))
        check("SessionEnd closes and is logged",
              bridge.map[key]?.state == .ended && log.all.last == "tg topic close 33f2544e thread=42")

        hook(store, sid, cwd: "/private/tmp/vj-s01-scratch", kind: .sessionStart(source: "resume"))
        bridge.handle(.live)
        let resumed = recorder.take()
        check("a resume plans a reopen", resumed == [.reopen(key, threadId: 42)], "\(resumed)")
        bridge.finish(resumed.first!, .ok(TelegramReply()))
        check("a resume reopens and is logged",
              bridge.map[key]?.state == .open && log.all.last == "tg topic reopen 33f2544e thread=42")
        bridge.reconcile()
        check("a third reconcile sends nothing", recorder.take().isEmpty)

        store.archive(key)
        bridge.handle(.archived)
        let archivedAgain = recorder.take()
        check("archive after a resume plans a silent close",
              archivedAgain == [.close(key, threadId: 42, state: .archived)], "\(archivedAgain)")
        bridge.finish(archivedAgain.first!, .ok(TelegramReply()))

        hook(store, sid, cwd: "/private/tmp/vj-s01-scratch", kind: .sessionStart(source: "resume"))
        bridge.handle(.live)
        let started = recorder.take()
        check("a SessionStart reopens an archived topic",
              started == [.reopen(key, threadId: 42)], "\(started)")
        bridge.finish(started.first!, .ok(TelegramReply()))

        store.beginRename(.session(NameKey.hook(host: key.host, sessionId: sid)))
        store.renameDraft = "Gone"
        store.commitRename()
        bridge.handle(.names)
        let goneOp = recorder.take()
        check("the deleted-topic case starts with a rename",
              goneOp.count == 1 && goneOp.first?.kind == .rename, "\(goneOp)")
        bridge.finish(goneOp.first!, .threadGone)
        check("threadGone drops the record", bridge.map[key] == nil)
        check("threadGone is logged", log.all.last == "tg topic gone 33f2544e thread=42")
        let recreated = recorder.take()
        check("threadGone recreates the topic on the next diff",
              recreated.count == 1 && recreated.first?.key == key && recreated.first?.kind == .create, "\(recreated)")
    }

    private static func checkTopicStatusText() {
        let key = SessionKey(host: SessionKey.local, sessionId: "abcdef1234567890")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let usage = HostUsage(fiveHour: UsageWindow(usedPercent: 8, resetsAt: now.addingTimeInterval(3600)),
                              sevenDay: UsageWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(86400)),
                              receivedAt: now)
        func event(_ kind: HookEventKind, _ background: BackgroundTasks? = nil) -> HookEvent {
            HookEvent(sessionId: key.sessionId, cwd: "/tmp/status", transcriptPath: "/tmp/status.jsonl",
                      permissionMode: nil, backgroundTasks: background, kind: kind)
        }
        func live(_ phase: SessionPhase, model: String? = nil, effort: String? = nil,
                  work: SessionWork = SessionWork(), place: SessionPlace? = .iterm("test-iterm")) -> LiveSession {
            var session = LiveSession(key: key, place: place, pid: nil, cwd: "/tmp/status",
                                      transcriptPath: "/tmp/status.jsonl", phase: phase, lastEventAt: now)
            session.model = model
            session.effort = effort
            session.work = work
            return session
        }
        func rendered(_ phase: SessionPhase) -> String {
            TopicStatus.text(for: live(phase, model: "Opus 5.5", effort: "xhigh"), usage: usage, readOnly: false, now: now)
        }
        let tail = "\nOpus 5.5 · XHigh\n5h 92% left · 7d 80% left"
        check("status text: starting", rendered(.starting) == "starting" + tail, rendered(.starting))
        check("status text: thinking", rendered(.thinking) == "thinking" + tail, rendered(.thinking))
        check("status text: working", rendered(.working) == "working" + tail, rendered(.working))
        let permission = PermissionAsk(tool: ToolCall(name: "Bash", input: .object([:]), useId: nil), suggestions: [])
        check("status text: needs approval", rendered(.needsPermission(permission)) == "needs approval · Bash" + tail,
              rendered(.needsPermission(permission)))
        let questionTool = ToolCall(name: "AskUserQuestion",
                                    input: .object(["questions": .array([.object(["question": .string("Proceed?")])])]),
                                    useId: nil)
        if let question = QuestionAsk(tool: questionTool) {
            check("status text: answering a question", rendered(.answeringQuestion(question)) == "asking a question" + tail,
                  rendered(.answeringQuestion(question)))
        } else {
            check("status text: answering a question", false, "fixture did not parse")
        }
        check("status text: done", rendered(.done(lastMessage: nil)) == "done" + tail, rendered(.done(lastMessage: nil)))
        check("status text: waiting", rendered(.waitingInput) == "waiting for you" + tail, rendered(.waitingInput))
        check("status text: compacting", rendered(.compacting(resume: .thinking)) == "compacting" + tail,
              rendered(.compacting(resume: .thinking)))
        check("status text: rate limited", rendered(.failed(error: "rate_limit")) == "rate-limited" + tail,
              rendered(.failed(error: "rate_limit")))
        check("status text: error", rendered(.failed(error: "overloaded")) == "error · overloaded" + tail,
              rendered(.failed(error: "overloaded")))
        check("status text: ended", rendered(.ended(reason: "prompt_input_exit")) == "ended" + tail,
              rendered(.ended(reason: "prompt_input_exit")))
        check("status text: no metadata is the label alone",
              TopicStatus.text(for: live(.thinking), usage: nil, readOnly: false, now: now) == "thinking")

        var countsWork = SessionWork()
        countsWork.apply(event(.stop(lastAssistantMessage: nil), BackgroundTasks(jobs: ["j1"])), at: now)
        countsWork.apply(event(.subagentStart(AgentOrigin(id: "a1", type: "general"))), at: now)
        countsWork.apply(event(.subagentStart(AgentOrigin(id: "a2", type: "general"))), at: now)
        for i in 1...3 {
            countsWork.apply(event(.taskCreated(TaskNote(id: "t\(i)", subject: "Task \(i)"))), at: now)
        }
        countsWork.apply(event(.taskCompleted(TaskNote(id: "t1", subject: "Task 1"))), at: now)
        let counted = TopicStatus.text(for: live(.thinking, work: countsWork), usage: nil, readOnly: false, now: now)
        check("status text: counts join subagents, jobs, and tasks",
              counted == "thinking\n2 subagents · 1 background job · 1 done, 2 open", counted)

        var doneWork = SessionWork()
        doneWork.apply(event(.subagentStart(AgentOrigin(id: "a1", type: "general"))), at: now)
        let doneRendered = TopicStatus.text(for: live(.done(lastMessage: nil), work: doneWork), usage: nil, readOnly: false, now: now)
        check("status text: a done phase with running background work reads working",
              doneRendered == "working\n1 subagent", doneRendered)

        check("status text: a read-only session appends the line",
              TopicStatus.text(for: live(.starting, model: "Opus 5.5", effort: "xhigh"), usage: usage, readOnly: true, now: now)
                == "starting" + tail + "\nread-only from Telegram")
        check("status text: an iTerm2 session is not read-only", !TopicStatus.readOnly(live(.starting, place: .iterm("x"))))
        check("status text: a background session is read-only", TopicStatus.readOnly(live(.starting, place: nil)))
    }

    private static func checkTopicStatusPlan() {
        let key = SessionKey(host: SessionKey.local, sessionId: "abcdef1234567890")
        func record(_ id: Int?, _ text: String?) -> TopicRecord {
            TopicRecord(threadId: 7, title: "proj · abcdef12", state: .open, updatedAt: Date(),
                        statusMessageId: id, statusText: text)
        }
        var map = TopicMap()
        map[key] = record(nil, nil)
        let starting = TopicView(title: "proj · abcdef12", state: .open, statusText: "starting")
        let post = TopicPlan.diff(views: [key: starting], map: map, inflight: [])
        check("status plan: an open topic with no status message posts one",
              post == [.postStatus(key, threadId: 7, text: "starting")], "\(post)")
        let postCalls = post.first?.calls(chatId: -100) ?? []
        let postFields = postCalls.first.map(fields) ?? [:]
        check("status plan: a post is one silent sendMessage in the thread",
              postCalls.map(\.method) == ["sendMessage"]
                && number(postFields["message_thread_id"]) == 7
                && number(postFields["chat_id"]) == -100
                && postFields["disable_notification"] as? Bool == true
                && postFields["text"] as? String == "starting",
              "\(postCalls.map(\.method)) \(postFields)")

        map[key] = record(nil, "starting")
        check("status plan: an attempted post text suppresses a repeat",
              TopicPlan.diff(views: [key: starting], map: map, inflight: []).isEmpty)

        map[key] = record(50, "starting")
        let thinking = TopicView(title: "proj · abcdef12", state: .open, statusText: "thinking")
        let edit = TopicPlan.diff(views: [key: thinking], map: map, inflight: [])
        check("status plan: a changed text edits the message",
              edit == [.editStatus(key, threadId: 7, messageId: 50, text: "thinking")], "\(edit)")
        let editCalls = edit.first?.calls(chatId: -100) ?? []
        let editFields = editCalls.first.map(fields) ?? [:]
        check("status plan: an edit is one editMessageText carrying the message id",
              editCalls.map(\.method) == ["editMessageText"]
                && number(editFields["message_id"]) == 50
                && number(editFields["chat_id"]) == -100
                && editFields["text"] as? String == "thinking",
              "\(editCalls.map(\.method)) \(editFields)")

        map[key] = record(50, "thinking")
        check("status plan: an unchanged text sends nothing",
              TopicPlan.diff(views: [key: thinking], map: map, inflight: []).isEmpty)

        map[key] = record(50, "starting")
        let working = TopicView(title: "proj · abcdef12", state: .open, statusText: "working")
        check("status plan: a status op in flight is not sent twice",
              TopicPlan.diff(views: [key: working], map: map,
                             inflight: [TopicOpKey(kind: .status, topic: key)]).isEmpty)

        let archived = TopicView(title: "proj · abcdef12", state: .archived, statusText: "working")
        let closedDiff = TopicPlan.diff(views: [key: archived], map: map, inflight: [])
        check("status plan: a closed topic plans no status work",
              closedDiff.filter { $0.kind == .status }.isEmpty, "\(closedDiff)")

        let pin = TopicOp.pinStatus(key, messageId: 50)
        let pinCalls = pin.calls(chatId: -100)
        let pinFields = pinCalls.first.map(fields) ?? [:]
        check("status plan: a pin is one silent pinChatMessage",
              pinCalls.map(\.method) == ["pinChatMessage"]
                && number(pinFields["message_id"]) == 50
                && number(pinFields["chat_id"]) == -100
                && pinFields["disable_notification"] as? Bool == true,
              "\(pinCalls.map(\.method)) \(pinFields)")
        check("status plan: a post plus its pin costs two calls",
              ((post.first?.calls(chatId: -100).count ?? 0) + pinCalls.count) == 2)
    }

    private static func checkTopicStatusBridge() {
        let dir = topicDir("statusbridge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = TopicTransportRecorder()
        let log = TopicLogRecorder()
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, log: { log.append($0) })
        bridge.start()
        let sid = "44f2544e-fb61-4cc9-811d-6f6f217ab16b"
        let key = SessionKey(host: SessionKey.local, sessionId: sid)
        hook(store, sid, cwd: "/tmp/status", kind: .sessionStart(source: "startup"))
        bridge.handle(.live)
        let creates = recorder.take()
        check("status bridge: a SessionStart plans one create",
              creates.count == 1 && creates.first?.kind == .create, "\(creates)")
        bridge.finish(creates.first!, .ok(TelegramReply(threadId: 55)))
        let posts = recorder.take()
        check("status bridge: a confirmed create plans one status post",
              posts == [.postStatus(key, threadId: 55, text: "starting")], "\(posts)")
        bridge.finish(posts.first!, .ok(TelegramReply(messageId: 99)))
        check("status bridge: a confirmed post stores the message id",
              bridge.map[key]?.statusMessageId == 99 && bridge.map[key]?.statusText == "starting")
        let pins = recorder.take()
        check("status bridge: a confirmed post plans one pin",
              pins == [.pinStatus(key, messageId: 99)], "\(pins)")
        bridge.finish(pins.first!, .ok(TelegramReply()))

        hook(store, sid, cwd: "/tmp/status", kind: .userPromptSubmit(prompt: "hello"))
        bridge.handle(.live)
        let edits = recorder.take()
        check("status bridge: a phase change plans one status edit",
              edits == [.editStatus(key, threadId: 55, messageId: 99, text: "thinking")], "\(edits)")
        bridge.finish(edits.first!, .notModified)
        check("status bridge: notModified updates the status text", bridge.map[key]?.statusText == "thinking")
        check("status bridge: a notModified edit plans nothing", recorder.take().isEmpty)

        hook(store, sid, cwd: "/tmp/status", kind: .taskCreated(TaskNote(id: "t1", subject: "Do it")))
        bridge.handle(.live)
        let taskEdits = recorder.take()
        check("status bridge: a task event plans only a status edit",
              taskEdits == [.editStatus(key, threadId: 55, messageId: 99, text: "thinking\n1 open")], "\(taskEdits)")
        bridge.finish(taskEdits.first!, .ok(TelegramReply()))
        check("status bridge: the task edit records the new text", bridge.map[key]?.statusText == "thinking\n1 open")

        hook(store, sid, cwd: "/tmp/status", kind: .taskCreated(TaskNote(id: "t2", subject: "More")))
        bridge.handle(.live)
        let failEdit = recorder.take()
        check("status bridge: a second task plans a status edit",
              failEdit == [.editStatus(key, threadId: 55, messageId: 99, text: "thinking\n2 open")], "\(failEdit)")
        bridge.finish(failEdit.first!, .failed(description: "Bad Request: message to edit not found"))
        check("status bridge: a failed edit clears the message id",
              bridge.map[key]?.statusMessageId == nil && bridge.map[key]?.statusText == nil)
        let reposts = recorder.take()
        check("status bridge: a failed edit plans one re-post",
              reposts == [.postStatus(key, threadId: 55, text: "thinking\n2 open")], "\(reposts)")
        bridge.finish(reposts.first!, .ok(TelegramReply(messageId: 100)))
        check("status bridge: the re-posted status stores the new message id",
              bridge.map[key]?.statusMessageId == 100 && bridge.map[key]?.statusText == "thinking\n2 open")
        let repin = recorder.take()
        check("status bridge: the re-post plans one pin",
              repin == [.pinStatus(key, messageId: 100)], "\(repin)")
        bridge.finish(repin.first!, .ok(TelegramReply()))

        hook(store, sid, cwd: "/tmp/status", kind: .taskCreated(TaskNote(id: "t3", subject: "Third")))
        bridge.handle(.live)
        let secondEdit = recorder.take()
        check("status bridge: a third task plans a status edit",
              secondEdit == [.editStatus(key, threadId: 55, messageId: 100, text: "thinking\n3 open")], "\(secondEdit)")
        bridge.finish(secondEdit.first!, .failed(description: "Bad Request: message to edit not found"))
        check("status bridge: a second failed edit does not re-post", recorder.take().isEmpty)
        check("status bridge: a second failed edit logs the failure", log.all.last == "tg status failed 44f2544e")
        check("status bridge: the second failed edit keeps the message id", bridge.map[key]?.statusMessageId == 100)

        hook(store, sid, cwd: "/tmp/status", kind: .taskCreated(TaskNote(id: "t4", subject: "Fourth")))
        bridge.handle(.live)
        let goneEdit = recorder.take()
        check("status bridge: a fourth task plans a status edit",
              goneEdit == [.editStatus(key, threadId: 55, messageId: 100, text: "thinking\n4 open")], "\(goneEdit)")
        bridge.finish(goneEdit.first!, .threadGone)
        check("status bridge: a threadGone status edit drops the record", bridge.map[key] == nil)
        check("status bridge: a threadGone status edit is logged", log.all.last == "tg topic gone 44f2544e thread=55")
        let recreated = recorder.take()
        check("status bridge: a dropped record recreates the topic",
              recreated.count == 1 && recreated.first?.kind == .create, "\(recreated)")
    }

    private static func checkTopicStatusMerge() {
        let dir = topicDir("statusmerge")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = TopicTransportRecorder()
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, log: { _ in })
        bridge.start()
        let sid = "55f2544e-fb61-4cc9-811d-6f6f217ab16b"
        hook(store, sid, cwd: "/tmp/merge", kind: .sessionStart(source: "startup"))
        bridge.handle(.live)
        bridge.finish(recorder.take().first!, .ok(TelegramReply(threadId: 66)))
        bridge.finish(recorder.take().first!, .ok(TelegramReply(messageId: 200)))
        bridge.finish(recorder.take().first!, .ok(TelegramReply()))

        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        var box = TelegramOutbox()
        for i in 0..<10 {
            hook(store, sid, cwd: "/tmp/merge", kind: .taskCreated(TaskNote(id: "m\(i)", subject: "Task \(i)")))
            bridge.handle(.live)
            guard let status = TopicPlan.diff(views: bridge.views(), map: bridge.map, inflight: [])
                .first(where: { $0.kind == .status }) else { continue }
            box.put(status.telegramOp(chatId: -100) { _ in }, now: t0)
        }
        guard case .send(let first) = box.next(now: t0) else {
            return check("status merge: the newest status replaces the queued edits", false)
        }
        let firstFields = first.op.calls.first.map(fields) ?? [:]
        check("status merge: the newest status replaces the queued edits",
              firstFields["text"] as? String == "starting\n10 open", "\(firstFields)")
        box.recordCall(now: t0, statusTopic: first.op.statusTopic)
        box.succeeded(first.op)

        let t1 = t0.addingTimeInterval(1)
        hook(store, sid, cwd: "/tmp/merge", kind: .taskCreated(TaskNote(id: "m10", subject: "Task 10")))
        bridge.handle(.live)
        let more = TopicPlan.diff(views: bridge.views(), map: bridge.map, inflight: [])
        if let nextStatus = more.first(where: { $0.kind == .status }) {
            box.put(nextStatus.telegramOp(chatId: -100) { _ in }, now: t1)
        }
        if case .wait(let until) = box.next(now: t1) {
            check("status merge: a queued edit waits out the 20 s floor", until == t0.addingTimeInterval(20), "\(until)")
        } else {
            check("status merge: a queued edit waits out the 20 s floor", false)
        }
        if case .send(let sent) = box.next(now: t0.addingTimeInterval(20)) {
            let sentFields = sent.op.calls.first.map(fields) ?? [:]
            check("status merge: the edit sends once the floor passes",
                  sentFields["text"] as? String == "starting\n11 open", "\(sentFields)")
        } else {
            check("status merge: the edit sends once the floor passes", false)
        }
    }

    private static func checkTopicCrashWindow() {
        let dir = topicDir("crash")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = TopicTransportRecorder()
        let sid = "abcdef1234567890"
        hook(store, sid, cwd: "/tmp/crash", kind: .sessionStart(source: "startup"))

        let first = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                   transport: recorder, log: { _ in })
        first.start()
        check("the first bridge plans a create", recorder.take().count == 1)

        let second = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, log: { _ in })
        second.start()
        let duplicates = recorder.take()
        check("a crash between create and save recreates one topic",
              duplicates.count == 1 && duplicates.first?.kind == .create, "\(duplicates)")
        check("the crash window leaves the stored map empty",
              TopicPersistence.load(from: dir).records.isEmpty)
    }

    private static func checkTopicDropAndGate() {
        let dir = topicDir("drop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SessionKey(host: SessionKey.local, sessionId: "dropped12345678")
        var map = TopicMap()
        map[key] = TopicRecord(threadId: 9, title: "proj · dropped1", state: .open,
                               updatedAt: Date(), statusMessageId: nil)
        try? TopicPersistence.save(map, to: dir)
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = TopicTransportRecorder()
        let bridge = TelegramBridge(store: store, supportDir: dir, isEnabled: { true },
                                    transport: recorder, log: { _ in })
        bridge.start()
        check("an adopted topic with no live session stays put", recorder.take().isEmpty)
        bridge.handle(.dropped([key]))
        let closes = recorder.take()
        check("a poll drop closes the topic with Session ended",
              closes == [.close(key, threadId: 9, state: .ended)], "\(closes)")

        let offDir = topicDir("off")
        defer { try? FileManager.default.removeItem(at: offDir) }
        let offStore = SessionStore(engine: Engine(path: "/nonexistent"))
        let offRecorder = TopicTransportRecorder()
        var enabled = false
        let offBridge = TelegramBridge(store: offStore, supportDir: offDir, isEnabled: { enabled },
                                       transport: offRecorder, log: { _ in })
        offBridge.start()
        hook(offStore, "0123456789abcdef", cwd: "/tmp/off", kind: .sessionStart(source: "startup"))
        offBridge.handle(.live)
        check("a disabled bridge sends no ops", offRecorder.take().isEmpty)
        enabled = true
        offBridge.reconcile()
        check("enabling the switch reconciles the map", offRecorder.take().count == 1)
    }

    private struct NotifyCall: Equatable {
        let host: String
        let sessionId: String
        let action: BridgeNotifyAction
    }

    private final class NotifyRecorder: BridgeNotifying, @unchecked Sendable {
        private let lock = NSLock()
        private var calls: [NotifyCall] = []

        func notify(host: String, sessionId: String, action: BridgeNotifyAction) {
            lock.withLock { calls.append(NotifyCall(host: host, sessionId: sessionId, action: action)) }
        }

        func take() -> [NotifyCall] { lock.withLock { defer { calls = [] }; return calls } }
    }

    private static func vmHook(_ store: SessionStore, _ sessionId: String, host: String, pane: String,
                               cwd: String, kind: HookEventKind) {
        let event = HookEvent(sessionId: sessionId, cwd: cwd, transcriptPath: "/tmp/\(sessionId).jsonl",
                              permissionMode: nil, kind: kind)
        store.apply(HookRequest(source: HookSource(pane: pane, iterm: nil, host: host), event: event, receivedAt: Date()))
    }

    static func checkBridgeNotify() async {
        let suite = "local.vibejump.selftest.notify.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TelegramSettings(defaults: defaults, secrets: EphemeralSecrets())
        settings.enabled = true
        let store = SessionStore(engine: Engine(path: "/nonexistent"))
        let recorder = NotifyRecorder()
        let dir = topicDir("notify")
        defer { try? FileManager.default.removeItem(at: dir) }
        let runtime = TelegramRuntime(settings: settings, store: store, supportDir: dir, notifier: recorder, log: { _ in })
        runtime.start(polling: false)
        defer { runtime.stop() }

        let host = "juniper@10.98.99.100"
        let sid = "e475df68-1a2b-4c3d-8e4f-000000000001"
        vmHook(store, sid, host: host, pane: "%91", cwd: "/home/juniper/kubespray", kind: .sessionStart(source: "startup"))

        store.beginRename(.session(NameKey.hook(host: host, sessionId: sid)))
        for letter in "kubespray-2" { store.renameDraft.append(letter) }
        check("a VM rename fires nothing while it is being typed", recorder.take().isEmpty)
        store.commitRename()
        check("committing a VM rename fires one rename notify",
              recorder.take() == [NotifyCall(host: host, sessionId: sid, action: .rename("kubespray-2"))])

        let key = SessionKey(host: host, sessionId: sid)
        store.archive(key)
        check("archiving a VM session fires one archive notify",
              recorder.take() == [NotifyCall(host: host, sessionId: sid, action: .archive)])
        store.unarchiveAll()
        check("unarchiving a VM session fires one unarchive notify",
              recorder.take() == [NotifyCall(host: host, sessionId: sid, action: .unarchive)])

        settings.enabled = false
        store.beginRename(.session(NameKey.hook(host: host, sessionId: sid)))
        store.renameDraft = "off"
        store.commitRename()
        check("a disabled Telegram switch sends no VM notify", recorder.take().isEmpty)
        settings.enabled = true

        let local = "10ca1000-0000-4000-8000-000000000001"
        hook(store, local, cwd: "/tmp/local", kind: .sessionStart(source: "startup"))
        store.beginRename(.session(NameKey.hook(host: SessionKey.local, sessionId: local)))
        store.renameDraft = "renamed-local"
        store.commitRename()
        store.archive(SessionKey(host: SessionKey.local, sessionId: local))
        store.unarchiveAll()
        check("a local rename, archive, and unarchive send no VM notify", recorder.take().isEmpty)

        check("the rename payload puts sessionId first and escapes the name",
              String(decoding: BridgeNotifyPayload.data(sessionId: "abc", action: .rename("ku \"x\"")), as: UTF8.self)
                == #"{"sessionId":"abc","rename":"ku \"x\""}"#)
        check("the archive payload is sessionId then archive",
              String(decoding: BridgeNotifyPayload.data(sessionId: "abc", action: .archive), as: UTF8.self)
                == #"{"sessionId":"abc","archive":true}"#)
        check("the unarchive payload is sessionId then unarchive",
              String(decoding: BridgeNotifyPayload.data(sessionId: "abc", action: .unarchive), as: UTF8.self)
                == #"{"sessionId":"abc","unarchive":true}"#)

        await checkBridgeNotifyPaneKey()
    }

    /// A pane-backed VM card renames under its tmux-session name key.
    private static func checkBridgeNotifyPaneKey() async {
        let suite = "local.vibejump.selftest.notify-pane.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TelegramSettings(defaults: defaults, secrets: EphemeralSecrets())
        settings.enabled = true
        let store = SessionStore(engine: .resolve())
        store.refresh()
        while let task = store.refreshTask { await task.value }
        let recorder = NotifyRecorder()
        let dir = topicDir("notify-pane")
        defer { try? FileManager.default.removeItem(at: dir) }
        let runtime = TelegramRuntime(settings: settings, store: store, supportDir: dir, notifier: recorder, log: { _ in })
        runtime.start(polling: false)
        defer { runtime.stop() }

        let host = "user@192.0.2.10"
        let sid = "feed0000-1111-4000-8000-000000000002"
        vmHook(store, sid, host: host, pane: "%0", cwd: "/home/user/kubespray", kind: .sessionStart(source: "startup"))
        store.beginRename(.session(NameKey.pane(host: host, session: "claude-my-project")))
        store.renameDraft = "from-pane"
        store.commitRename()
        check("a pane-keyed VM rename resolves to the session id and notifies once",
              recorder.take() == [NotifyCall(host: host, sessionId: sid, action: .rename("from-pane"))])
    }

    static func checkRuntimeReadiness() async {
        let suite = "local.vibejump.selftest.readiness.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let token = "424242:VJ-FAKE-TG-TOKEN"
        let settings = TelegramSettings(defaults: defaults, secrets: EphemeralSecrets())
        settings.enabled = true
        settings.chatId = "-1005617049053"
        let lines = TopicLogRecorder()
        let dir = topicDir("readiness")
        defer { try? FileManager.default.removeItem(at: dir) }
        let runtime = TelegramRuntime(settings: settings, store: SessionStore(engine: Engine(path: "/nonexistent")),
                                      supportDir: dir, notifier: NotifyRecorder(), log: { lines.append($0) })
        runtime.start(polling: false)
        defer { runtime.stop() }
        func settle() async { try? await Task.sleep(for: .milliseconds(30)) }

        check("a missing token is logged at start", lines.all == ["tg idle reason=noToken"], "\(lines.all)")
        settings.saveToken(token, account: TelegramSettings.macAccount)
        await settle()
        check("saving the token moves the idle reason on", lines.all.last == "tg idle reason=noAllowedUsers", "\(lines.all)")
        settings.chatId = "-1005617049053"
        settings.pollConflict = false
        await settle()
        check("a write that keeps readiness logs nothing", lines.all.count == 2, "\(lines.all)")
        for typed in ["2", "26", "263847120"] {
            settings.allowedUserIds = typed
            await settle()
        }
        check("typing an allowed id logs ready once", lines.all.suffix(1) == ["tg ready"] && lines.all.count == 3, "\(lines.all)")
        settings.allowedUserIds = ""
        await settle()
        check("clearing the allowlist logs the idle reason again", lines.all.last == "tg idle reason=noAllowedUsers" && lines.all.count == 4, "\(lines.all)")
        settings.enabled = false
        await settle()
        check("turning the switch off logs nothing", lines.all.count == 4, "\(lines.all)")
        settings.allowedUserIds = "263847120"
        settings.enabled = true
        await settle()
        check("turning the switch on when ready logs ready", lines.all.last == "tg ready" && lines.all.count == 5, "\(lines.all)")
        settings.removeToken(TelegramSettings.macAccount)
        await settle()
        check("removing the token logs why", lines.all.last == "tg idle reason=noToken", "\(lines.all)")
        check("no readiness line carries the token", !lines.all.contains { $0.contains(token) })
    }
}
