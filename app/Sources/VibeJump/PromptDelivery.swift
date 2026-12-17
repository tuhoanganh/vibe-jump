import Carbon
import Foundation

/// What reading a Local Machine session's iTerm2 screen gives.
enum ITermScreen: Equatable, Sendable {
    case text(String)
    case gone
    /// The Apple event failed, by its error number (-1743 is a missing Automation grant).
    case failed(Int)
}

enum ITermGrab: Equatable, Sendable {
    case screen(text: String, columns: Int, rows: Int)
    case gone
    case failed(Int)
}

/// What typing into a Local Machine session's iTerm2 tab did.
enum ITermTyping: Equatable, Sendable {
    case sent
    /// The screen no longer matched the one the box was checked on, so nothing was typed.
    case changed
    case gone
    /// The Apple event failed before anything was typed.
    case failed(Int)
    /// A write failed in a way that may have typed the text, so it may sit in the box unsubmitted.
    case partial(Int)

    /// The listed numbers refuse the text write before typing (-1728 and -1719 measured on a moved tab, nothing typed).
    /// Any other may have typed: a write that timed out (-1712) at 1 s was measured to have typed all of its text.
    init(textWriteError code: Int) {
        self = [-1728, -1719, -1743, -600, -1708, -1700].contains(code) ? .failed(code) : .partial(code)
    }
}

/// What Local Machine delivery asks of iTerm2. The prompt text is an Apple event parameter, never script source.
@MainActor protocol ITermScripting {
    func screen(session: String) -> ITermScreen
    func styledScreen(session: String) -> Result<StyledScreen, ITermAPIFailure>
    /// Types `text` and then Enter, only while the session's screen still equals `expected`.
    func type(session: String, expected: String, text: String) -> ITermTyping
    func grab(session: String) -> ITermGrab
    func key(session: String, bytes: String) -> ITermTyping
    func typeNow(session: String, expectedBox: String, text: String, submit: String) -> ITermTyping
}

extension ITermScripting {
    func grab(session: String) -> ITermGrab { .failed(0) }
    func key(session: String, bytes: String) -> ITermTyping { .failed(0) }
    func typeNow(session: String, expectedBox: String, text: String, submit: String) -> ITermTyping {
        .failed(0)
    }
}

/// For a test instance and the self-test: no iTerm2 is ever addressed.
struct ITermUnavailable: ITermScripting {
    func screen(session: String) -> ITermScreen { .failed(0) }
    func styledScreen(session: String) -> Result<StyledScreen, ITermAPIFailure> { .failure(.cookie(0)) }
    func type(session: String, expected: String, text: String) -> ITermTyping { .failed(0) }
    func grab(session: String) -> ITermGrab { .failed(0) }
    func key(session: String, bytes: String) -> ITermTyping { .failed(0) }
    func typeNow(session: String, expectedBox: String, text: String, submit: String) -> ITermTyping {
        .failed(0)
    }
}

/// Types a Telegram prompt into a Local Machine session's iTerm2 tab (S0.3): one `write text` with the lines joined by
/// newlines, which arrives as one multi-line prompt, then Enter. It types only into a box that reads empty. The plain
/// screen is read first, then the styled one, which alone tells Claude's faint suggestion from the owner's text; the
/// AppleScript then compares the plain screen again in the same handler right before it types. What that compare
/// can't see is a change that leaves the plain screen as it was, landing between the styled read and the write, one
/// Apple event round trip: Tab or right-arrow accepting all or part of the suggestion, or a paste of the same text.
///
/// An Apple event that fails before anything is typed holds the prompt for the queue's retry, and only the
/// `attempts`-th failure in a row for the same prompt fails it.
///
/// A draft the previous try also found, with the same text and cursor, is cleared with Ctrl-C as the Remote Machine
/// clears one, at most once per `clearEvery` per session, and the prompt goes on the next try. The two tries, 10 s
/// apart, stand in for the Remote Machine's two reads 1 s apart, since the main actor must not sleep.
@MainActor final class LocalPromptDelivery {
    static let attempts = 3
    static let clearEvery: TimeInterval = 10

    let script: ITermScripting
    let vim: () -> Bool
    let clock: () -> Date
    let log: (String) -> Void
    private var failures: [String: (prompt: Int, count: Int)] = [:]
    private var drafts: [String: String] = [:]
    private var cleared: [String: Date] = [:]

    init(script: ITermScripting, vim: @escaping () -> Bool = { ClaudeSettings.vimMode() },
         clock: @escaping () -> Date = Date.init, log: @escaping (String) -> Void = { AppLog.write($0) }) {
        self.script = script
        self.vim = vim
        self.clock = clock
        self.log = log
    }

    func deliver(prompt: Int, place: SessionPlace?, lines: [String], sid8: String) -> PromptOutcome {
        guard case .iterm(let value)? = place, case .iterm(let session) = CardTarget.iterm(hookValue: value) else {
            log("tg prompt iterm \(sid8) no-session")
            return .failed
        }
        switch attempt(session: session, lines: lines, sid8: sid8) {
        case .settled(let outcome):
            failures[session] = nil
            return outcome
        case .failedBeforeTyping(let step, let code):
            let count = (failures[session].flatMap { $0.prompt == prompt ? $0.count : nil } ?? 0) + 1
            log("tg prompt iterm \(sid8) \(step)-failed code=\(code) attempt=\(count)/\(Self.attempts)")
            guard count < Self.attempts else {
                failures[session] = nil
                return .failed
            }
            failures[session] = (prompt, count)
            return .heldUnknown
        }
    }

    private enum Attempt {
        case settled(PromptOutcome)
        case failedBeforeTyping(step: String, code: Int)
    }

    private func attempt(session: String, lines: [String], sid8: String) -> Attempt {
        let screen: String
        switch script.screen(session: session) {
        case .text(let text): screen = text
        case .gone:
            log("tg prompt iterm \(sid8) gone")
            return .settled(.failed)
        case .failed(let code):
            return .failedBeforeTyping(step: "read", code: code)
        }
        let box: BoxKind
        var cursor = ""
        switch script.styledScreen(session: session) {
        case .success(let styled):
            box = PromptBox.classify(styled, vim: vim()).kind
            cursor = "\(styled.cursor)"
        case .failure(let failure):
            log("tg prompt iterm \(sid8) api=\(failure.word)")
            box = PromptBox.classifyPlain(screen, vim: vim()).kind
        }
        guard box != .draft else {
            let draft = cursor + "\n" + (PromptBox.boxText(in: screen.components(separatedBy: "\n")) ?? screen)
            return .settled(clear(session: session, draft: draft, sid8: sid8))
        }
        drafts[session] = nil
        if let held = PromptOutcome(holding: box) { return .settled(held) }
        switch script.type(session: session, expected: screen, text: lines.joined(separator: "\n")) {
        case .sent: return .settled(.delivered)
        case .changed: return .settled(.heldBusy)
        case .gone:
            log("tg prompt iterm \(sid8) gone")
            return .settled(.failed)
        case .failed(let code):
            return .failedBeforeTyping(step: "type", code: code)
        case .partial(let code):
            log("tg prompt iterm \(sid8) type-partial code=\(code)")
            return .settled(.failed)
        }
    }
}

extension LocalPromptDelivery {
    private func clear(session: String, draft: String, sid8: String) -> PromptOutcome {
        let now = clock()
        let due = cleared[session].map { now.timeIntervalSince($0) >= Self.clearEvery } ?? true
        guard drafts[session] == draft, due else {
            drafts[session] = draft
            return .heldDraft
        }
        drafts[session] = nil
        guard case .sent = script.key(session: session, bytes: CommandKey.ctrlC.bytes) else { return .heldUnknown }
        cleared[session] = now
        log("tg prompt iterm \(sid8) cleared")
        return .heldCleared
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
    /// `vjsession` finds the session in one Apple event and returns iTerm2's own specifier for it, `session id "<unique
    /// ID>" of tab N of window id W` (measured), which fails with -1719 or -1728 once the tab moves rather than name
    /// another session.
    ///
    /// A read gets 1 s, against a measured worst of 12 ms for find, check, and read together. A write gets 2 s:
    /// iTerm2 3.7.9 holds a `write text` reply up to 1.02 s (measured) when the session prints nothing back. All of
    /// it blocks the main actor, so vjscreen takes at most 3 s and vjtype at most 7.2 s.
    private static let source = """
    on vjsession(sessionId)
      tell application "iTerm2"
        with timeout of 1 second
          set found to every session of every tab of every window whose unique ID is sessionId
        end timeout
      end tell
      repeat with byWindow in found
        repeat with byTab in byWindow
          if (count of byTab) > 0 then
            set s to item 1 of byTab
            tell application "iTerm2"
              with timeout of 1 second
                if (unique ID of s) is sessionId then return s
              end timeout
            end tell
          end if
        end repeat
      end repeat
      return missing value
    end vjsession

    on vjscreen(sessionId)
      if application "iTerm2" is not running then return {"gone", ""}
      set s to my vjsession(sessionId)
      if s is missing value then return {"gone", ""}
      tell application "iTerm2"
        with timeout of 1 second
          return {"text", contents of s}
        end timeout
      end tell
    end vjscreen

    on vjtype(sessionId, expected, body)
      if application "iTerm2" is not running then return "gone"
      set s to my vjsession(sessionId)
      if s is missing value then return "gone"
      tell application "iTerm2"
        with timeout of 1 second
          considering case, diacriticals, hyphens, punctuation and white space
            if (contents of s) is not expected then return "changed"
          end considering
        end timeout
        with timeout of 2 seconds
          try
            tell s to write text body newline NO
          on error number code
            return {"text-failed", code}
          end try
          -- S0.3 measured the multi-line Enter as its own write after the text, not in the same burst.
          tell current application to delay 0.2
          try
            tell s to write text (character id 13) newline NO
          on error number code
            return {"enter-failed", code}
          end try
        end timeout
      end tell
      return "sent"
    end vjtype

    on vjgrab(sessionId)
      if application "iTerm2" is not running then return {"gone", ""}
      set s to my vjsession(sessionId)
      if s is missing value then return {"gone", ""}
      tell application "iTerm2"
        with timeout of 1 second
          return {"text", contents of s, columns of s, rows of s}
        end timeout
      end tell
    end vjgrab

    on vjkey(sessionId, body)
      if application "iTerm2" is not running then return "gone"
      set s to my vjsession(sessionId)
      if s is missing value then return "gone"
      tell application "iTerm2"
        with timeout of 2 seconds
          try
            tell s to write text body newline NO
          on error number code
            return {"text-failed", code}
          end try
        end timeout
      end tell
      return "sent"
    end vjkey

    on vjtypenow(sessionId, expectedBox, body, submit)
      if application "iTerm2" is not running then return "gone"
      set s to my vjsession(sessionId)
      if s is missing value then return "gone"
      tell application "iTerm2"
        with timeout of 1 second
          if (contents of s) does not contain expectedBox then return "changed"
        end timeout
        with timeout of 2 seconds
          try
            tell s to write text body newline NO
          on error number code
            return {"text-failed", code}
          end try
          tell current application to delay 0.2
          try
            if submit is "send-now" then
              tell s to write text ((character id 24) & (character id 19)) newline NO
            else
              tell s to write text (character id 13) newline NO
            end if
          on error number code
            return {"submit-failed", code}
          end try
        end timeout
      end tell
      return "sent"
    end vjtypenow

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
            if reply.numberOfItems == 2, let write = reply.atIndex(1)?.stringValue {
                let code = Int(reply.atIndex(2)?.int32Value ?? 0)
                return write == "text-failed" ? ITermTyping(textWriteError: code) : .partial(code)
            }
            switch reply.stringValue {
            case "sent": return .sent
            case "changed": return .changed
            default: return .gone
            }
        case .failure(let error):
            return .failed(error.code)
        }
    }

    func grab(session: String) -> ITermGrab {
        switch call("vjgrab", [session]) {
        case .success(let reply):
            guard reply.numberOfItems == 4, reply.atIndex(1)?.stringValue == "text" else { return .gone }
            return .screen(text: reply.atIndex(2)?.stringValue ?? "",
                           columns: Int(reply.atIndex(3)?.int32Value ?? 0),
                           rows: Int(reply.atIndex(4)?.int32Value ?? 0))
        case .failure(let error):
            return .failed(error.code)
        }
    }

    func key(session: String, bytes: String) -> ITermTyping {
        switch call("vjkey", [session, bytes]) {
        case .success(let reply):
            if reply.numberOfItems == 2, let write = reply.atIndex(1)?.stringValue {
                let code = Int(reply.atIndex(2)?.int32Value ?? 0)
                return write == "text-failed" ? ITermTyping(textWriteError: code) : .partial(code)
            }
            switch reply.stringValue {
            case "sent": return .sent
            default: return .gone
            }
        case .failure(let error):
            return .failed(error.code)
        }
    }

    func typeNow(session: String, expectedBox: String, text: String, submit: String) -> ITermTyping {
        let marker = submit == "\u{18}\u{13}" ? "send-now" : "enter"
        switch call("vjtypenow", [session, expectedBox, text, marker]) {
        case .success(let reply):
            if reply.numberOfItems == 2, let write = reply.atIndex(1)?.stringValue {
                let code = Int(reply.atIndex(2)?.int32Value ?? 0)
                return write == "text-failed" ? ITermTyping(textWriteError: code) : .partial(code)
            }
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
