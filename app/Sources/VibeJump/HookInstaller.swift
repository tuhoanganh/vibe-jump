import Foundation

enum HookInstallStatus: Equatable { case absent, current, stale }

enum HookInstaller {
    struct InstallError: Error, CustomStringConvertible {
        let description: String
    }

    static let marker = "VibeJump/hook.curlrc"
    static let curlConfigName = "hook.curlrc"
    private static func render(timeout: Int, replyDiscarded: Bool) -> String {
        #"f="$HOME/Library/Application Support/VibeJump/hook.curlrc"; [ -r "$f" ] && /usr/bin/curl -sf --connect-timeout 1 -m \#(timeout) -K "$f" -H "X-VJ-Iterm: $ITERM_SESSION_ID" -H "X-VJ-Pid: $PPID" --data-binary @-\#(replyDiscarded ? " -o /dev/null" : ""); exit 0"#
    }

    static let command = render(timeout: 3, replyDiscarded: true)
    static let permissionCommand = render(timeout: 86400, replyDiscarded: false)

    private static let events: [(name: String, matcher: String?)] = [
        ("SessionStart", "startup|resume|clear|fork"), ("UserPromptSubmit", nil), ("PreToolUse", nil), ("PermissionRequest", nil),
        ("PostToolUse", nil), ("Notification", nil), ("Stop", nil), ("SessionEnd", nil),
        ("PreCompact", nil), ("PostCompact", nil), ("StopFailure", nil),
        ("SubagentStart", nil), ("SubagentStop", nil), ("TaskCreated", nil), ("TaskCompleted", nil),
    ]

    private static func desiredGroup(_ name: String, matcher: String?) -> OrderedJSON {
        let held = name == "PermissionRequest"
        let hook = OrderedJSON.object([
            .init(key: "type", value: .string("command")),
            .init(key: "command", value: .string(held ? permissionCommand : command)),
            .init(key: "timeout", value: .number(held ? "86400" : "5")),
        ])
        var members: [OrderedJSON.Member] = []
        if let matcher { members.append(.init(key: "matcher", value: .string(matcher))) }
        members.append(.init(key: "hooks", value: .array([hook])))
        return .object(members)
    }

    private static func isOurs(_ hook: OrderedJSON) -> Bool {
        hook["command"]?.stringValue?.contains(marker) == true
    }

    private static func ourHookCount(in group: OrderedJSON) -> Int {
        group["hooks"]?.elements?.filter(isOurs).count ?? 0
    }

    static func status(of settings: OrderedJSON) -> HookInstallStatus {
        guard let events = settings["hooks"]?.members else { return .absent }
        let total = events.reduce(0) { $0 + ($1.value.elements ?? []).reduce(0) { $0 + ourHookCount(in: $1) } }
        if total == 0 { return .absent }
        guard total == Self.events.count else { return .stale }
        for (name, matcher) in Self.events {
            let groups = (settings["hooks"]?[name]?.elements ?? []).filter { ourHookCount(in: $0) > 0 }
            guard groups.count == 1, groups[0] == desiredGroup(name, matcher: matcher) else { return .stale }
        }
        return .current
    }

    static func installing(into settings: OrderedJSON) throws -> OrderedJSON {
        if status(of: settings) == .current { return settings }
        guard case .object(var top) = try uninstalling(from: settings) else { throw InstallError(description: "settings is not a JSON object") }
        var hooksIndex = top.firstIndex { $0.key == "hooks" }
        if hooksIndex == nil {
            top.append(.init(key: "hooks", value: .object([])))
            hooksIndex = top.count - 1
        }
        guard let hi = hooksIndex, case .object(var events) = top[hi].value else { throw InstallError(description: "\"hooks\" is not an object") }
        for (name, matcher) in Self.events {
            let group = desiredGroup(name, matcher: matcher)
            if let index = events.firstIndex(where: { $0.key == name }) {
                guard case .array(var groups) = events[index].value else { throw InstallError(description: "hooks.\(name) is not an array") }
                groups.append(group)
                events[index].value = .array(groups)
            } else {
                events.append(.init(key: name, value: .array([group])))
            }
        }
        top[hi].value = .object(events)
        return .object(top)
    }

    static func uninstalling(from settings: OrderedJSON) throws -> OrderedJSON {
        guard case .object(var top) = settings else { throw InstallError(description: "settings is not a JSON object") }
        guard let hi = top.firstIndex(where: { $0.key == "hooks" }) else { return settings }
        guard case .object(let events) = top[hi].value else { throw InstallError(description: "\"hooks\" is not an object") }

        var removedAny = false
        var kept: [OrderedJSON.Member] = []
        for event in events {
            guard case .array(let groups) = event.value else { kept.append(event); continue }
            var keptGroups: [OrderedJSON] = []
            var touched = false
            for group in groups {
                guard case .object(var members) = group, let gi = members.firstIndex(where: { $0.key == "hooks" }),
                      case .array(let hooks) = members[gi].value, hooks.contains(where: isOurs)
                else { keptGroups.append(group); continue }
                touched = true
                let remaining = hooks.filter { !isOurs($0) }
                if remaining.isEmpty { continue }
                members[gi].value = .array(remaining)
                keptGroups.append(.object(members))
            }
            if !touched { kept.append(event); continue }
            removedAny = true
            if !keptGroups.isEmpty { kept.append(.init(key: event.key, value: .array(keptGroups))) }
        }
        guard removedAny else { return settings }
        if kept.isEmpty { top.remove(at: hi) } else { top[hi].value = .object(kept) }
        return .object(top)
    }

    static var userSettingsFile: URL {
        let home = getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        return URL(fileURLWithPath: home).appendingPathComponent(".claude/settings.json")
    }

    /// nil when the file does not exist.
    static func settings(ofFile file: URL) throws -> OrderedJSON? {
        let target = file.resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        return try OrderedJSON.parse(try Data(contentsOf: target))
    }

    static func status(ofFile file: URL) throws -> HookInstallStatus {
        try settings(ofFile: file).map(status(of:)) ?? .absent
    }

    /// Re-installs the hooks when they are stale, and re-wraps the statusLine when another tool has rewritten it. Does nothing while the hooks are off.
    @discardableResult
    static func upgradeIfStale(file: URL = userSettingsFile, supportDir: URL, isTestInstance: Bool, log: (String) -> Void = AppLog.write) -> Bool {
        guard !isTestInstance else { return false }
        do {
            guard let settings = try settings(ofFile: file) else { return false }
            let hooks = status(of: settings)
            guard hooks != .absent else { return false }
            let line = try statuslineState(of: settings, command: statuslineCommand(in: supportDir))
            if line == .wrapped { try writeStatuslineScript(in: supportDir) }
            guard hooks == .stale || line == .unwrapped else { return false }
            let result = try installAll(into: file, supportDir: supportDir)
            if result.changed { log("hooks upgraded, backup \(result.backup?.path ?? "none")") }
            return result.changed
        } catch {
            log("hooks upgrade failed: \(error)")
            return false
        }
    }

    /// `beforeWrite` runs after the backup and before the settings file is replaced, so a failure there leaves the settings as they were.
    static func apply(_ transform: (OrderedJSON) throws -> OrderedJSON, to file: URL, now: Date = Date(),
                      beforeWrite: () throws -> Void = {}) throws -> (changed: Bool, backup: URL?) {
        let target = file.resolvingSymlinksInPath()
        let fm = FileManager.default
        func read() throws -> Data? { fm.fileExists(atPath: target.path) ? try Data(contentsOf: target) : nil }

        for _ in 0..<3 {
            let original = try read()
            let parsed = try OrderedJSON.parse(original ?? Data("{}".utf8))
            let result = try transform(parsed)
            if result == parsed { return (false, nil) }
            guard try read() == original else { continue }

            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            var backup: URL?
            var mode: mode_t = 0o600
            if let original {
                mode = mode_t((try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int) ?? 0o600)
                backup = try writeBackup(original, of: target, mode: mode, now: now)
            }
            try beforeWrite()
            try writeAtomically(Data(result.rendered().utf8), to: target, mode: mode)
            return (true, backup)
        }
        throw InstallError(description: "settings file kept changing, nothing was written")
    }

    private static func writeBackup(_ data: Data, of target: URL, mode: mode_t, now: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stem = "\(target.lastPathComponent).vibejump-\(formatter.string(from: now))"
        for attempt in 0..<1000 {
            let url = target.deletingLastPathComponent().appendingPathComponent(attempt == 0 ? "\(stem).bak" : "\(stem)-\(attempt).bak")
            do {
                try createExclusively(data, at: url, mode: mode)
                return url
            } catch let error as POSIXError where error.code == .EEXIST { continue }
        }
        throw InstallError(description: "could not pick a free backup name")
    }

    private static func createExclusively(_ data: Data, at url: URL, mode: mode_t) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fchmod(fd, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        fsync(fd)
    }

    static func writeAtomically(_ data: Data, to target: URL, mode: mode_t) throws {
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).vibejump-tmp-\(UUID().uuidString.prefix(8))")
        do {
            try createExclusively(data, at: temp, mode: mode)
            guard rename(temp.path, target.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }

    static func curlConfig(for config: HookServerConfig) -> String {
        """
        url = "http://127.0.0.1:\(config.port)/hook"
        header = "Authorization: Bearer \(config.token)"
        header = "Content-Type: application/json"

        """
    }

    static func writeCurlConfig(_ config: HookServerConfig, in dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try writeAtomically(Data(curlConfig(for: config).utf8), to: dir.appendingPathComponent(curlConfigName), mode: 0o600)
    }

    static func removeCurlConfig(in dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(curlConfigName))
    }

    static func runCommandLine(_ args: [String], supportDir: URL) -> Int32 {
        var file = userSettingsFile
        if let flag = args.firstIndex(of: "--settings") {
            guard args.indices.contains(flag + 1) else { print("error: --settings needs a path"); return 1 }
            file = URL(fileURLWithPath: args[flag + 1])
        }
        do {
            switch args.first {
            case "install":
                let result = try installAll(into: file, supportDir: supportDir)
                print(result.changed ? "install: changed, backup \(result.backup?.path ?? "none")" : "install: unchanged")
            case "uninstall":
                let result = try uninstallAll(from: file, supportDir: supportDir)
                print(result.changed ? "uninstall: changed, backup \(result.backup?.path ?? "none")" : "uninstall: unchanged")
            case "status":
                let settings = try settings(ofFile: file)
                print("status: \(settings.map(status(of:)) ?? .absent)")
                print("statusline: \(try settings.map { try statuslineState(of: $0, command: statuslineCommand(in: supportDir)) } ?? .unwrapped)")
            default:
                print("error: usage --hooks install|uninstall|status [--settings <path>]")
                return 1
            }
            return 0
        } catch {
            print("error: \(error)")
            return 1
        }
    }
}
