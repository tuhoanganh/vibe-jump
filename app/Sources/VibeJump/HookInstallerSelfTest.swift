import Foundation

private let plain = #"""
      {
        "hooks": [
          {
            "type": "command",
            "command": "/Users/user/.config/iterm2/cc-status"
          }
        ]
      }
"""#

private let islandGroup = #"""
      {
        "matcher": "*",
        "hooks": [
          {
            "type": "command",
            "command": "/bin/sh -c '/Users/user/.vibe-island/bin/vibe-island-bridge --source claude; exit 0'",
            "timeout": 86400
          }
        ]
      }
"""#

private let rtkGroup = #"""
      {
        "matcher": "Bash",
        "hooks": [
          {
            "type": "command",
            "command": "rtk hook claude"
          }
        ]
      }
"""#

private let fixture = #"""
{
  "env": {
    "API_KEY": "fake-key-123",
    "TEXT": "café ✳ \"quoted\" back\\slash line\nbreak\ttab \u001f http://example.com/a"
  },
  "permissions": {
    "allow": [
      "Bash(ls:*)",
      "Read(//tmp/**)"
    ],
    "deny": [],
    "defaultMode": "default"
  },
  "statusLine": {
    "type": "command",
    "command": "/Users/user/.claude/statusline.sh",
    "padding": 0
  },
  "ratio": 0.3,
  "big": 86400,
  "neg": -1,
  "exp": 1e3,
  "flag": true,
  "off": false,
  "nothing": null,
  "empty": {},
  "hooks": {
    "SessionStart": [
\#(plain),
\#(islandGroup)
    ],
    "UserPromptSubmit": [
\#(plain),
\#(islandGroup)
    ],
    "PreToolUse": [
\#(islandGroup),
\#(rtkGroup)
    ],
    "Notification": [
\#(plain)
    ],
    "Stop": [
\#(plain),
\#(islandGroup)
    ],
    "PreCompact": [
\#(plain)
    ]
  }
}

"""#

private struct ShellResult: Sendable {
    let status: Int32
    let out: Data
    let err: Data
}

extension SelfTest {
    private static func parsed(_ text: String) -> OrderedJSON? { try? OrderedJSON.parse(Data(text.utf8)) }

    private static func markedCount(_ json: OrderedJSON) -> Int {
        json.rendered().components(separatedBy: HookInstaller.marker).count - 1
    }

    private static func mode(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
    }

    private static func groups(_ json: OrderedJSON, _ event: String) -> [OrderedJSON] {
        json["hooks"]?[event]?.elements ?? []
    }

    private static func runHook(home: URL, body: String) async -> ShellResult? {
        await withCheckedContinuation { continuation in
            let process = Process()
            let (stdin, stdout, stderr) = (Pipe(), Pipe(), Pipe())
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", HookInstaller.command]
            process.environment = ["HOME": home.path, "ITERM_SESSION_ID": "w0t0p0:TEST"]
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = stderr
            process.terminationHandler = { finished in
                continuation.resume(returning: ShellResult(status: finished.terminationStatus,
                                                           out: stdout.fileHandleForReading.readDataToEndOfFile(),
                                                           err: stderr.fileHandleForReading.readDataToEndOfFile()))
            }
            do { try process.run() } catch { continuation.resume(returning: nil); return }
            try? stdin.fileHandleForWriting.write(contentsOf: Data(body.utf8))
            try? stdin.fileHandleForWriting.close()
        }
    }

    static func checkHookInstaller() async {
        guard let original = parsed(fixture) else { check("fixture parses", false); return }
        check("parse then render reproduces the settings bytes exactly", original.rendered() == fixture)

        let invalid = ["{\"a\":1,}", "{\"a\":1} // note", "{\"a\":1} x", "{\"a\":\"open", "[1,]", "{\"a\":\"\\ud800\"}", "{\"a\":\"\u{01}\"}"]
        check("parse rejects trailing comma, comment, trailing garbage, unterminated string, lone surrogate and raw control character",
              invalid.allSatisfy { parsed($0) == nil })
        check("parse keeps duplicate keys in order", parsed("{\"a\":1,\"a\":2}")?.members?.map(\.key) == ["a", "a"])
        check("parse decodes a surrogate pair", parsed("[\"\\ud83d\\ude00\"]") == .array([.string("😀")]))

        guard let installed = try? HookInstaller.installing(into: original) else { check("install succeeds", false); return }
        check("install adds exactly 15 marked hooks and status becomes current",
              markedCount(original) == 0 && markedCount(installed) == 15 && HookInstaller.status(of: installed) == .current && HookInstaller.status(of: original) == .absent)
        let eventNames = ["SessionStart", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse", "Notification", "Stop", "SessionEnd", "PreCompact", "PostCompact", "StopFailure", "SubagentStart", "SubagentStop", "TaskCreated", "TaskCompleted"]
        check("install keeps every original group in order ahead of ours",
              eventNames.allSatisfy { Array(groups(installed, $0).prefix(groups(original, $0).count)) == groups(original, $0) })
        check("installed SessionStart group carries the matcher and the others carry none",
              groups(installed, "SessionStart").last?["matcher"]?.stringValue == "startup|resume|clear|fork" && groups(installed, "Stop").last?["matcher"] == nil)

        check("install twice equals install once", (try? HookInstaller.installing(into: installed))?.rendered() == installed.rendered())

        let noHooks = OrderedJSON.object(original.members?.filter { $0.key != "hooks" } ?? [])
        for (label, base) in [("the fixture", original), ("a fixture without hooks", noHooks), ("an empty object", OrderedJSON.object([]))] {
            let roundTrip = (try? HookInstaller.installing(into: base)).flatMap { try? HookInstaller.uninstalling(from: $0) }
            check("uninstall after install restores \(label) byte for byte", roundTrip?.rendered() == base.rendered())
        }

        let marked = installed.rendered()
        if let range = marked.range(of: "--connect-timeout 1") {
            var older = marked
            older.replaceSubrange(range, with: "--connect-timeout 2")
            let stale = parsed(older)
            let repaired = stale.flatMap { try? HookInstaller.installing(into: $0) }
            check("an older marked command reads as stale and install repairs it to current with 15 hooks",
                  stale.map(HookInstaller.status(of:)) == .stale && repaired.map(HookInstaller.status(of:)) == .current && repaired.map(markedCount) == 15)
        } else { check("an older marked command reads as stale and install repairs it to current with 15 hooks", false) }

        if case .object(var top) = installed, let hi = top.firstIndex(where: { $0.key == "hooks" }), case .object(let events) = top[hi].value {
            top[hi].value = .object(events.filter { !["PostCompact", "StopFailure"].contains($0.key) }.map { member in
                member.key == "PreCompact" ? .init(key: member.key, value: .array(groups(original, "PreCompact"))) : member
            })
            let eight = OrderedJSON.object(top)
            check("a previous 8-hook install reads as stale", HookInstaller.status(of: eight) == .stale)
            check("install repairs a previous 8-hook install to 15 hooks, once", (try? HookInstaller.installing(into: eight)).map { HookInstaller.status(of: $0) == .current && markedCount($0) == 15 } == true)
        } else { check("a previous 8-hook install reads as stale", false) }

        if case .object(var top) = installed, let hi = top.firstIndex(where: { $0.key == "hooks" }), case .object(var events) = top[hi].value,
           let si = events.firstIndex(where: { $0.key == "Stop" }), case .array(var stop) = events[si].value, let foreign = parsed(rtkGroup.replacingOccurrences(of: "      ", with: "")) {
            stop.append(foreign)
            events[si].value = .array(stop)
            top[hi].value = .object(events)
            let withForeign = OrderedJSON.object(top)
            check("a foreign group after ours keeps status current and install leaves it unchanged",
                  HookInstaller.status(of: withForeign) == .current && (try? HookInstaller.installing(into: withForeign)) == withForeign)
        } else { check("a foreign group after ours keeps status current and install leaves it unchanged", false) }

        check("install throws when hooks is not an object", (try? parsed("{\"hooks\": []}").map(HookInstaller.installing(into:))) == nil)
        check("install throws when an event value is not an array", (try? parsed("{\"hooks\": {\"Stop\": 1}}").map(HookInstaller.installing(into:))) == nil)

        checkInstalledCommand()
        checkFileShell()
        checkCurlConfig()
        await checkHookShell()
        checkPortReplacement()
        checkStatuslineWrap()
        await checkStatuslineScript()
    }

    private static func checkInstalledCommand() {
        let command = HookInstaller.command
        check("installed command carries the marker, discards output, always exits 0 and holds no secret",
              command.contains(HookInstaller.marker) && command.contains("-o /dev/null") && command.contains("exit 0")
                  && !command.contains("Authorization") && !command.contains("Bearer"))
    }

    private static func checkFileShell() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("settings.json")
        let fm = FileManager.default
        func baks() -> [URL] { ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "bak" } }
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fm.createFile(atPath: file.path, contents: Data(fixture.utf8), attributes: [.posixPermissions: 0o600])

        let first = try? HookInstaller.apply(HookInstaller.installing(into:), to: file)
        let backup = first?.backup.flatMap { try? Data(contentsOf: $0) }
        check("file install reports changed and writes a 0600 backup of the original bytes",
              first?.changed == true && backup == Data(fixture.utf8) && first?.backup.flatMap(mode) == 0o600 && mode(file) == 0o600)
        check("file status is current after install", (try? HookInstaller.status(ofFile: file)) == .current)
        let second = try? HookInstaller.apply(HookInstaller.installing(into:), to: file)
        check("second file install reports unchanged and makes no new backup", second?.changed == false && second?.backup == nil && baks().count == 1)
        let removed = try? HookInstaller.apply(HookInstaller.uninstalling(from:), to: file)
        check("file uninstall restores the original bytes", removed?.changed == true && (try? Data(contentsOf: file)) == Data(fixture.utf8))

        let moment = Date()
        _ = try? HookInstaller.apply(HookInstaller.installing(into:), to: file, now: moment)
        _ = try? HookInstaller.apply(HookInstaller.uninstalling(from:), to: file, now: moment)
        _ = try? HookInstaller.apply(HookInstaller.installing(into:), to: file, now: moment)
        check("backups made in the same second get distinct names", baks().count == Set(baks().map(\.lastPathComponent)).count && baks().count >= 3)

        let bad = Data("{nope".utf8)
        try? bad.write(to: file)
        let threw = (try? HookInstaller.apply(HookInstaller.installing(into:), to: file)) == nil
        check("invalid JSON makes install throw and leaves the file byte-identical", threw && (try? Data(contentsOf: file)) == bad)

        let missing = dir.appendingPathComponent("missing.json")
        let none = try? HookInstaller.apply(HookInstaller.uninstalling(from:), to: missing)
        check("uninstall on a missing file reports unchanged and creates no file", none?.changed == false && !fm.fileExists(atPath: missing.path))
        let created = try? HookInstaller.apply(HookInstaller.installing(into:), to: missing)
        check("install on a missing file creates a 0600 file with current status and no backup",
              created?.changed == true && created?.backup == nil && mode(missing) == 0o600 && (try? HookInstaller.status(ofFile: missing)) == .current)
    }

    private static func checkCurlConfig() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = HookServerConfig(port: 31234, token: "tok")
        try? HookInstaller.writeCurlConfig(config, in: dir)
        let file = dir.appendingPathComponent(HookInstaller.curlConfigName)
        let text = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        check("curl config is 0600 and holds the url, bearer and content type lines",
              mode(file) == 0o600 && text == "url = \"http://127.0.0.1:31234/hook\"\nheader = \"Authorization: Bearer tok\"\nheader = \"Content-Type: application/json\"\n"
                  && HookInstaller.curlConfig(for: config) == text)
        HookInstaller.removeCurlConfig(in: dir)
        check("removeCurlConfig deletes the file", !FileManager.default.fileExists(atPath: file.path))
    }

    private static func checkHookShell() async {
        let home = tempDir()
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: home); try? FileManager.default.removeItem(at: dir) }
        let supportDir = home.appendingPathComponent("Library/Application Support/VibeJump")
        let body = "{\"session_id\":\"shell-test\",\"cwd\":\"/\",\"transcript_path\":\"/t\",\"hook_event_name\":\"Stop\"}"

        check("hook command with no hook.curlrc exits 0 with no output", await {
            let result = await runHook(home: home, body: body)
            return result?.status == 0 && result?.out.isEmpty == true && result?.err.isEmpty == true
        }())

        let log = HookEventLog()
        guard let (server, config) = await startServer(dir: dir, log: log, handler: { request in
            await MainActor.run { log.record(request) }
            return .empty
        }) else { check("shell test server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: supportDir)
        let live = await runHook(home: home, body: body)
        let reached = await waitFor {
            log.entries.contains { if case .accepted(let r) = $0.outcome { return r.source.iterm == "w0t0p0:TEST" } else { return false } }
        }
        check("hook command reaches a live server with the iTerm id, exits 0 and prints nothing",
              reached && live?.status == 0 && live?.out.isEmpty == true)

        let deadDir = tempDir()
        defer { try? FileManager.default.removeItem(at: deadDir) }
        if let dead = try? HookServerConfig.loadOrCreate(in: deadDir) {
            try? HookInstaller.writeCurlConfig(dead, in: supportDir)
            let result = await runHook(home: home, body: body)
            check("hook command against a dead port exits 0 with no stdout or stderr",
                  result?.status == 0 && result?.out.isEmpty == true && result?.err.isEmpty == true)
        } else { check("hook command against a dead port exits 0 with no stdout or stderr", false) }
    }

    private static func checkPortReplacement() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let first = try? HookServerConfig.loadOrCreate(in: dir), let next = try? first.replacingPort(in: dir) else {
            check("port replacement runs", false); return
        }
        let file = dir.appendingPathComponent(HookServerConfig.fileName)
        check("port replacement picks a new port, keeps the token and writes 0600",
              next.port != first.port && next.token == first.token && mode(file) == 0o600 && (try? HookServerConfig.loadOrCreate(in: dir)) == next)
    }

    private static let islandSettings = #"""
    {
      "env": {
        "K": "v"
      },
      "statusLine": {
        "type": "command",
        "command": "/x/vibe-island-statusline-chain",
        "padding": 0,
        "refreshInterval": 5
      },
      "model": "x"
    }

    """#

    private static func checkStatuslineWrap() {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let support = dir.appendingPathComponent("Application Support/VibeJump")
        let file = dir.appendingPathComponent("settings.json")
        let nextFile = support.appendingPathComponent(HookInstaller.statuslineNextName)
        let scriptFile = support.appendingPathComponent(HookInstaller.statuslineScriptName)
        guard let ours = try? HookInstaller.statuslineCommand(in: support) else { check("statusline command builds", false); return }
        func baks() -> [URL] { ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension == "bak" } }
        func put(_ text: String) { try? fm.createDirectory(at: dir, withIntermediateDirectories: true); fm.createFile(atPath: file.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) }
        func text() -> String { (try? String(contentsOf: file, encoding: .utf8)) ?? "" }
        func line(_ json: OrderedJSON?) -> OrderedJSON? { json?["statusLine"] }
        func current() -> OrderedJSON? { try? HookInstaller.settings(ofFile: file) ?? nil }
        func next() -> String? { try? String(contentsOf: nextFile, encoding: .utf8) }

        check("the statusLine command quotes the support directory path that holds a space",
              ours == "sh \"\(support.path)/statusline.sh\"" && ours.contains(HookInstaller.statuslineMarker) && ours.contains(" Support/"))

        put(islandSettings)
        let wrapped = try? HookInstaller.installAll(into: file, supportDir: support)
        let keys = line(current())?.members?.map(\.key)
        check("wrapping a Vibe Island statusLine keeps its other keys and swaps only the command",
              wrapped?.changed == true && keys == ["type", "command", "padding", "refreshInterval"] && line(current())?["command"]?.stringValue == ours
                  && line(current())?["padding"] == .number("0") && line(current())?["refreshInterval"] == .number("5"))
        check("the original command is saved exactly in a 0600 next file and the script is 0755",
              next() == "/x/vibe-island-statusline-chain" && mode(nextFile) == 0o600 && mode(scriptFile) == 0o755 && (try? String(contentsOf: scriptFile, encoding: .utf8)) == HookInstaller.statuslineScript)
        check("one backup holds the original bytes and the hooks were installed in the same write",
              baks().count == 1 && wrapped?.backup.flatMap { try? String(contentsOf: $0, encoding: .utf8) } == islandSettings && (try? HookInstaller.status(ofFile: file)) == .current)

        let second = try? HookInstaller.installAll(into: file, supportDir: support)
        check("running install again changes nothing and makes no new backup", second?.changed == false && second?.backup == nil && baks().count == 1 && next() == "/x/vibe-island-statusline-chain")
        check("a wrapped statusLine is never wrapped again and its own command is never saved as next",
              current().map { HookInstaller.wrappingStatusline($0, command: ours).next == nil } == true
                  && HookInstaller.statuslineState(of: current() ?? .null, command: ours) == .wrapped)
        let other = parsed("{\"statusLine\":{\"type\":\"command\",\"command\":\"sh \\\"/elsewhere/VibeJump/statusline.sh\\\"\"}}") ?? .null
        check("another VibeJump wrapper path counts as ours", HookInstaller.statuslineState(of: other, command: ours) == .wrapped && HookInstaller.wrappingStatusline(other, command: ours).next == nil)

        let removed = try? HookInstaller.uninstallAll(from: file, supportDir: support)
        check("uninstall restores the exact original bytes and removes the script and next file",
              removed?.changed == true && text() == islandSettings && !fm.fileExists(atPath: nextFile.path) && !fm.fileExists(atPath: scriptFile.path))

        _ = try? HookInstaller.installAll(into: file, supportDir: support)
        put(text().replacingOccurrences(of: ours.replacingOccurrences(of: "\"", with: "\\\""), with: "/y/island-v2"))
        check("a rewritten statusLine reads as unwrapped", HookInstaller.statuslineState(of: current() ?? .null, command: ours) == .unwrapped && (try? HookInstaller.status(ofFile: file)) == .current)
        var lines: [String] = []
        let skipped = HookInstaller.upgradeIfStale(file: file, supportDir: support, isTestInstance: true) { lines.append($0) }
        check("upgrade on launch leaves the rewritten statusLine alone for a test instance", !skipped && lines.isEmpty && line(current())?["command"]?.stringValue == "/y/island-v2")
        let before = baks().count
        let upgraded = HookInstaller.upgradeIfStale(file: file, supportDir: support, isTestInstance: false) { lines.append($0) }
        check("upgrade on launch re-wraps it with the new command saved and one new backup",
              upgraded && line(current())?["command"]?.stringValue == ours && next() == "/y/island-v2" && baks().count == before + 1 && lines.count == 1 && line(current())?["padding"] == .number("0"))
        check("upgrade on launch then leaves a wrapped install alone", !HookInstaller.upgradeIfStale(file: file, supportDir: support, isTestInstance: false) { lines.append($0) } && baks().count == before + 1)
        let off = dir.appendingPathComponent("hooks-off.json")
        try? Data(islandSettings.utf8).write(to: off)
        check("upgrade on launch does not wrap while the hooks are off",
              !HookInstaller.upgradeIfStale(file: off, supportDir: support, isTestInstance: false) && (try? String(contentsOf: off, encoding: .utf8)) == islandSettings)
        _ = try? HookInstaller.uninstallAll(from: file, supportDir: support)
        check("uninstall after a re-wrap restores the rewritten command", line(current())?["command"]?.stringValue == "/y/island-v2" && (try? HookInstaller.status(ofFile: file)) == .absent)

        let bare = "{\n  \"model\": \"x\"\n}\n"
        put(bare)
        _ = try? HookInstaller.installAll(into: file, supportDir: support)
        check("an absent statusLine is added with an empty next",
              line(current())?.members?.map(\.key) == ["type", "command"] && line(current())?["command"]?.stringValue == ours && next() == "")
        _ = try? HookInstaller.uninstallAll(from: file, supportDir: support)
        check("uninstall removes the added statusLine and restores the original bytes", text() == bare && !fm.fileExists(atPath: nextFile.path))

        for (label, shape) in [("a string", "\"statusLine\": \"echo hi\""), ("a non-command type", "\"statusLine\": {\n    \"type\": \"static\",\n    \"text\": \"x\"\n  }"),
                               ("an empty command", "\"statusLine\": {\n    \"type\": \"command\",\n    \"command\": \"  \"\n  }")] {
            let odd = "{\n  \"model\": \"x\",\n  \(shape)\n}\n"
            put(odd)
            try? fm.removeItem(at: nextFile)
            _ = try? HookInstaller.installAll(into: file, supportDir: support)
            let settings = current() ?? .null
            check("a statusLine that is \(label) is skipped while the hooks still install",
                  HookInstaller.statuslineState(of: settings, command: ours) == .unsupported && settings["statusLine"] == (parsed(odd)?["statusLine"]) && !fm.fileExists(atPath: nextFile.path)
                      && HookInstaller.status(of: settings) == .current)
            _ = try? HookInstaller.uninstallAll(from: file, supportDir: support)
            check("uninstall after skipping \(label) restores the original bytes", text() == odd)
        }

        let slash = dir.appendingPathComponent("a\"b")
        check("a support path that cannot be quoted is refused", (try? HookInstaller.statuslineCommand(in: slash)) == nil)
    }

    private static func runWrapper(command: String, input: String) async -> ShellResult? {
        await withCheckedContinuation { continuation in
            let process = Process()
            let (stdin, stdout, stderr) = (Pipe(), Pipe(), Pipe())
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = ["PATH": "/usr/bin:/bin"]
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = stderr
            process.terminationHandler = { finished in
                continuation.resume(returning: ShellResult(status: finished.terminationStatus,
                                                           out: stdout.fileHandleForReading.readDataToEndOfFile(),
                                                           err: stderr.fileHandleForReading.readDataToEndOfFile()))
            }
            do { try process.run() } catch { continuation.resume(returning: nil); return }
            try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try? stdin.fileHandleForWriting.close()
        }
    }

    private static func checkStatuslineScript() async {
        let root = tempDir(), serverDir = tempDir()
        defer { for url in [root, serverDir] { try? FileManager.default.removeItem(at: url) } }
        let support = root.appendingPathComponent("Application Support/VibeJump")
        guard let command = try? HookInstaller.statuslineCommand(in: support), (try? HookInstaller.writeStatuslineScript(in: support)) != nil else {
            check("wrapper script is written", false); return
        }
        let input = "{\"session_id\":\"w1\",\"model\":{\"display_name\":\"Opus 5.5\"}}\n\n"
        func setNext(_ text: String?) {
            let url = support.appendingPathComponent(HookInstaller.statuslineNextName)
            if let text { try? Data(text.utf8).write(to: url) } else { try? FileManager.default.removeItem(at: url) }
        }

        setNext("printf 'LINE:'; cat")
        let bare = await runWrapper(command: command, input: input)
        check("with no hook.curlrc the wrapper still prints the next command's output on the exact input and exits 0",
              bare?.status == 0 && bare.map { String(decoding: $0.out, as: UTF8.self) } == "LINE:" + input && bare?.err.isEmpty == true)

        var posts = 0
        var seen: [SessionMeta] = []
        guard let (server, config) = await startServer(dir: serverDir, log: HookEventLog(), handler: { _ in .empty }, statusline: { post in
            await MainActor.run { posts += 1; if let meta = post.meta { seen.append(meta) } }
        }) else { check("wrapper test server starts", false); return }
        defer { server.stop() }
        try? HookInstaller.writeCurlConfig(config, in: support)
        let live = await runWrapper(command: command, input: input)
        check("with a live app the wrapper prints the same output and exits 0", live?.status == 0 && live.map { String(decoding: $0.out, as: UTF8.self) } == "LINE:" + input)
        let reached = await waitFor(seconds: 5) { posts >= 1 }
        try? await Task.sleep(for: .milliseconds(300))
        check("it posts exactly once with the statusline header", reached && posts == 1 && seen == [SessionMeta(sessionId: "w1", model: "Opus 5.5", effort: nil)], "\(posts) \(seen)")

        setNext(nil)
        let none = await runWrapper(command: command, input: input)
        check("with no next command the wrapper prints nothing and exits 0", none?.status == 0 && none?.out.isEmpty == true)
        setNext("exit 7")
        let failing = await runWrapper(command: command, input: input)
        check("a failing next command does not change the exit status", failing?.status == 0)

        let deadDir = tempDir()
        defer { try? FileManager.default.removeItem(at: deadDir) }
        if let dead = try? HookServerConfig.loadOrCreate(in: deadDir) {
            try? HookInstaller.writeCurlConfig(dead, in: support)
            setNext("cat")
            let result = await runWrapper(command: command, input: input)
            check("against a dead port the wrapper still passes through, silently", result?.status == 0 && result.map { String(decoding: $0.out, as: UTF8.self) } == input && result?.err.isEmpty == true)
        } else { check("against a dead port the wrapper still passes through, silently", false) }
    }
}
