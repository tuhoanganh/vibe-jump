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
        checkTopicPersistence()
        checkTopicLifecycle()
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
                               updatedAt: Date())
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
                                  updatedAt: Date())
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
                               updatedAt: Date(timeIntervalSince1970: 1_800_000_000))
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
                               updatedAt: Date())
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
}
