import Carbon
import Foundation

/// What reading a Mac session's iTerm2 screen gives.
enum ITermScreen: Equatable, Sendable {
    case text(String)
    case gone
    /// The Apple event failed, by its error number (-1743 is a missing Automation grant).
    case failed(Int)
}

/// What typing into a Mac session's iTerm2 tab did.
enum ITermTyping: Equatable, Sendable {
    case sent
    /// The screen no longer matched the one the box was checked on, so nothing was typed.
    case changed
    case gone
    case failed(Int)
}

/// What Mac delivery asks of iTerm2. The prompt text is an Apple event parameter, never script source.
@MainActor protocol ITermScripting {
    func screen(session: String) -> ITermScreen
    func styledScreen(session: String) -> Result<StyledScreen, ITermAPIFailure>
    /// Types `text` and then Enter, only while the session's screen still equals `expected`.
    func type(session: String, expected: String, text: String) -> ITermTyping
}

/// For a test instance and the self-test: no iTerm2 is ever addressed.
struct ITermUnavailable: ITermScripting {
    func screen(session: String) -> ITermScreen { .failed(0) }
    func styledScreen(session: String) -> Result<StyledScreen, ITermAPIFailure> { .failure(.cookie(0)) }
    func type(session: String, expected: String, text: String) -> ITermTyping { .failed(0) }
}

/// Types a Telegram prompt into a Mac session's iTerm2 tab (S0.3): one `write text` with the lines joined by
/// newlines, which arrives as one multi-line prompt, then Enter. It types only into a box that reads empty. The plain
/// screen is read first, then the styled one, which alone tells Claude's faint suggestion from the owner's text; the
/// AppleScript then compares the plain screen again in the same handler right before it types. What that compare
/// can't see is a change that leaves the plain screen as it was, landing between the styled read and the write, one
/// Apple event round trip: Tab or right-arrow accepting all or part of the suggestion, or a paste of the same text.
@MainActor struct MacPromptDelivery {
    let script: ITermScripting
    var vim: () -> Bool = { ClaudeSettings.vimMode() }
    var log: (String) -> Void = { AppLog.write($0) }

    func deliver(place: SessionPlace?, lines: [String], sid8: String) -> PromptOutcome {
        guard case .iterm(let value)? = place, case .iterm(let session) = CardTarget.iterm(hookValue: value) else {
            log("tg prompt iterm \(sid8) no-session")
            return .failed
        }
        let screen: String
        switch script.screen(session: session) {
        case .text(let text): screen = text
        case .gone:
            log("tg prompt iterm \(sid8) gone")
            return .failed
        case .failed(let code):
            log("tg prompt iterm \(sid8) read-failed code=\(code)")
            return .failed
        }
        let box: BoxKind
        switch script.styledScreen(session: session) {
        case .success(let styled): box = PromptBox.classify(styled, vim: vim())
        case .failure(let failure):
            log("tg prompt iterm \(sid8) api=\(failure.word)")
            box = PromptBox.classifyPlain(screen, vim: vim())
        }
        if let held = PromptOutcome(holding: box) { return held }
        switch script.type(session: session, expected: screen, text: lines.joined(separator: "\n")) {
        case .sent: return .delivered
        case .changed: return .heldBusy
        case .gone:
            log("tg prompt iterm \(sid8) gone")
            return .failed
        case .failed(let code):
            log("tg prompt iterm \(sid8) type-failed code=\(code)")
            return .failed
        }
    }
}

/// Claude Code's user settings, read for the one key prompt delivery needs.
enum ClaudeSettings {
    /// Whether `editorMode` is vim, so an idle box out of insert mode would run typed letters as commands. A file
    /// that exists but can't be read counts as vim, which only holds prompts.
    static func vimMode(home: String = NSHomeDirectory()) -> Bool {
        let url = URL(fileURLWithPath: home).appendingPathComponent(".claude/settings.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return true }
        return root["editorMode"] as? String == "vim"
    }
}

/// The real iTerm2 scripting, in process. The session id, the expected screen, and the prompt reach the handlers as
/// Apple event parameters. A cookie opens one API connection only (measured: a second got HTTP 401).
@MainActor final class ITermAppleScript: ITermScripting {
    private static let source = """
    on vjscreen(sessionId)
      if application "iTerm2" is not running then return {"gone", ""}
      tell application "iTerm2"
        with timeout of 10 seconds
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if (unique ID of s) is sessionId then return {"text", contents of s}
              end repeat
            end repeat
          end repeat
        end timeout
      end tell
      return {"gone", ""}
    end vjscreen

    on vjtype(sessionId, expected, body)
      if application "iTerm2" is not running then return "gone"
      tell application "iTerm2"
        with timeout of 10 seconds
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if (unique ID of s) is sessionId then
                  considering case, diacriticals, hyphens, punctuation and white space
                    if (contents of s) is not expected then return "changed"
                  end considering
                  tell s to write text body newline NO
                  -- S0.3 measured the multi-line Enter as its own write after the text, not in the same burst.
                  tell current application to delay 0.2
                  tell s to write text (character id 13) newline NO
                  return "sent"
                end if
              end repeat
            end repeat
          end repeat
        end timeout
      end tell
      return "gone"
    end vjtype

    on vjcookie(appName)
      if application "iTerm2" is not running then return ""
      tell application "iTerm2"
        with timeout of 2 seconds
          return request cookie and key for app named appName
        end timeout
      end tell
    end vjcookie
    """

    private var compiled: NSAppleScript?

    func screen(session: String) -> ITermScreen {
        switch call("vjscreen", [session]) {
        case .success(let reply):
            guard reply.numberOfItems == 2, reply.atIndex(1)?.stringValue == "text" else { return .gone }
            return .text(reply.atIndex(2)?.stringValue ?? "")
        case .failure(let error):
            return .failed(error.code)
        }
    }

    func styledScreen(session: String) -> Result<StyledScreen, ITermAPIFailure> {
        let socket = ITermAPISocket()
        switch call("vjcookie", [socket.advisoryName]) {
        case .success(let reply):
            guard let cookie = reply.stringValue.flatMap(ITermCookie.init) else { return .failure(.cookie(0)) }
            return socket.exchange(ITermBuffer.request(session: session), cookie: cookie).flatMap(ITermBuffer.screen)
        case .failure(let error):
            return .failure(.cookie(error.code))
        }
    }

    func type(session: String, expected: String, text: String) -> ITermTyping {
        switch call("vjtype", [session, expected, text]) {
        case .success(let reply):
            switch reply.stringValue {
            case "sent": return .sent
            case "changed": return .changed
            default: return .gone
            }
        case .failure(let error):
            return .failed(error.code)
        }
    }

    private struct ScriptError: Error {
        let code: Int
    }

    private func call(_ handler: String, _ arguments: [String]) -> Result<NSAppleEventDescriptor, ScriptError> {
        guard let script = loaded() else { return .failure(ScriptError(code: -1)) }
        let parameters = NSAppleEventDescriptor.list()
        for (index, argument) in arguments.enumerated() {
            parameters.insert(NSAppleEventDescriptor(string: argument), at: index + 1)
        }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite),
                                           eventID: AEEventID(kASSubroutineEvent),
                                           targetDescriptor: .currentProcess(),
                                           returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setDescriptor(NSAppleEventDescriptor(string: handler), forKeyword: AEKeyword(keyASSubroutineName))
        event.setParam(parameters, forKeyword: keyDirectObject)
        var error: NSDictionary?
        let reply = script.executeAppleEvent(event, error: &error)
        if let error { return .failure(ScriptError(code: (error[NSAppleScript.errorNumber] as? Int) ?? -1)) }
        return .success(reply)
    }

    private func loaded() -> NSAppleScript? {
        if let compiled { return compiled }
        guard let script = NSAppleScript(source: Self.source) else { return nil }
        var error: NSDictionary?
        guard script.compileAndReturnError(&error) else { return nil }
        compiled = script
        return script
    }
}
