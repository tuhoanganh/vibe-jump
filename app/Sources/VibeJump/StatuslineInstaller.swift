import Foundation

enum StatuslineState: Equatable { case wrapped, unwrapped, unsupported }

/// Puts VibeJump's wrapper in front of the user's statusLine command. The original command is kept in
/// `statusline.next` next to the script, which runs it with the same stdin after posting a copy to the app.
extension HookInstaller {
    static let statuslineMarker = "VibeJump/statusline.sh"
    static let statuslineScriptName = "statusline.sh"
    static let statuslineNextName = "statusline.next"

    static let statuslineScript = #"""
    #!/bin/sh
    # VibeJump statusLine wrapper: posts the statusLine JSON to the app in the background, then pipes the
    # same JSON to the original statusLine command (statusline.next), whose output is the status line.
    d=${0%/*}
    input=$(cat; echo x); input=${input%x}
    if [ -r "$d/hook.curlrc" ] && [ -x /usr/bin/curl ]; then
      { printf '%s' "$input" | /usr/bin/curl -sf --connect-timeout 1 -m 2 -K "$d/hook.curlrc" -H "X-VJ-Kind: statusline" --data-binary @- -o /dev/null; } >/dev/null 2>&1 &
    fi
    if [ -s "$d/statusline.next" ]; then
      printf '%s' "$input" | sh -c "$(cat "$d/statusline.next")"
    fi
    exit 0

    """#

    static func statuslineCommand(in dir: URL) throws -> String {
        guard !dir.path.contains(where: { "\"$`\\\n".contains($0) }) else {
            throw InstallError(description: "support directory path cannot be quoted for the statusLine command")
        }
        return "sh \"\(dir.path)/\(statuslineScriptName)\""
    }

    private static func isOurStatusline(_ command: String, _ ours: String) -> Bool {
        command == ours || command.contains(statuslineMarker)
    }

    private static func statuslineCommandText(_ line: OrderedJSON) -> String? {
        guard line["type"]?.stringValue == "command", let command = line["command"]?.stringValue,
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return command
    }

    static func statuslineState(of settings: OrderedJSON, command ours: String) -> StatuslineState {
        guard let line = settings["statusLine"] else { return .unwrapped }
        guard line.members != nil, let command = statuslineCommandText(line) else { return .unsupported }
        return isOurStatusline(command, ours) ? .wrapped : .unwrapped
    }

    /// `next` is the original command to save, "" for an absent statusLine, and nil when the file needs no change.
    static func wrappingStatusline(_ settings: OrderedJSON, command ours: String) -> (settings: OrderedJSON, next: String?) {
        guard case .object(var top) = settings, statuslineState(of: settings, command: ours) == .unwrapped else { return (settings, nil) }
        guard let index = top.firstIndex(where: { $0.key == "statusLine" }), case .object(var members) = top[index].value,
              let ci = members.firstIndex(where: { $0.key == "command" }), let original = members[ci].value.stringValue else {
            top.append(.init(key: "statusLine", value: .object([.init(key: "type", value: .string("command")),
                                                                .init(key: "command", value: .string(ours))])))
            return (.object(top), "")
        }
        members[ci].value = .string(ours)
        top[index].value = .object(members)
        return (.object(top), original)
    }

    static func unwrappingStatusline(_ settings: OrderedJSON, command ours: String, next: String?) -> OrderedJSON {
        guard case .object(var top) = settings, statuslineState(of: settings, command: ours) == .wrapped,
              let index = top.firstIndex(where: { $0.key == "statusLine" }), case .object(var members) = top[index].value,
              let ci = members.firstIndex(where: { $0.key == "command" }) else { return settings }
        guard let next, !next.isEmpty else {
            top.remove(at: index)
            return .object(top)
        }
        members[ci].value = .string(next)
        top[index].value = .object(members)
        return .object(top)
    }

    static func writeStatuslineScript(in dir: URL) throws {
        let target = dir.appendingPathComponent(statuslineScriptName)
        let data = Data(statuslineScript.utf8)
        if (try? Data(contentsOf: target)) == data, access(target.path, X_OK) == 0 { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try writeAtomically(data, to: target, mode: 0o755)
    }

    private static func readStatuslineNext(in dir: URL) -> String? {
        (try? String(contentsOf: dir.appendingPathComponent(statuslineNextName), encoding: .utf8)).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Hooks and statusLine wrapper in one settings write, so there is one backup and nothing changes when both are current.
    static func installAll(into file: URL, supportDir: URL, now: Date = Date()) throws -> (changed: Bool, backup: URL?) {
        let ours = try statuslineCommand(in: supportDir)
        var next: String?
        try writeStatuslineScript(in: supportDir)
        return try apply({ settings in
            let wrapped = wrappingStatusline(try installing(into: settings), command: ours)
            next = wrapped.next
            return wrapped.settings
        }, to: file, now: now, beforeWrite: {
            guard let next else { return }
            try writeAtomically(Data(next.utf8), to: supportDir.appendingPathComponent(statuslineNextName), mode: 0o600)
        })
    }

    static func uninstallAll(from file: URL, supportDir: URL, now: Date = Date()) throws -> (changed: Bool, backup: URL?) {
        let ours = try statuslineCommand(in: supportDir)
        let next = readStatuslineNext(in: supportDir)
        let result = try apply({ unwrappingStatusline(try uninstalling(from: $0), command: ours, next: next) }, to: file, now: now)
        if try settings(ofFile: file).map({ statuslineState(of: $0, command: ours) }) != .wrapped {
            for name in [statuslineScriptName, statuslineNextName] {
                try? FileManager.default.removeItem(at: supportDir.appendingPathComponent(name))
            }
        }
        return result
    }
}
