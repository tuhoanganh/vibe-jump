import AppKit
import Foundation

extension SelfTest {
    static func checkPanelBehavior(_ engine: Engine) async {
        checkPromptText()
        await checkPromptOnStore(engine)
        checkHoverClose()
        checkOutsideClick()
        checkOutsideClickWindows()
        await checkAutoOpenFocus(engine)
        checkCloseDelaySetting()
        await checkExpansion(engine)
    }

    private static func checkPromptText() {
        let notification = """
        <task-notification>
        <task-id>bso060jk9</task-id>
        <tool-use-id>toolu_011GRdBexample</tool-use-id>
        <output-file>/tmp/out.txt</output-file>
        <status>completed</status>
        <summary>Background command finished</summary>
        </task-notification>
        """
        check("a task notification is not a prompt", PromptText.display(notification) == nil)
        check("a notification after leading blank lines is not a prompt", PromptText.display("\n  " + notification) == nil)
        check("a system reminder is not a prompt", PromptText.display("<system-reminder>\nThe task tools haven't been used recently.\n</system-reminder>") == nil)
        check("a slash command with arguments shows its name and arguments",
              PromptText.display("<command-message>review</command-message>\n<command-name>/review</command-name>\n<command-args>123 --fast</command-args>") == "/review 123 --fast")
        check("a slash command without arguments shows its name",
              PromptText.display("<command-message>init</command-message>\n<command-name>/init</command-name>") == "/init"
              && PromptText.display("<command-name>/init</command-name>\n<command-args></command-args>") == "/init")
        check("a slash command with the tags in another order is read the same",
              PromptText.display("<command-args>now</command-args><command-name>/loop</command-name>") == "/loop now")
        check("a bash command shows as a shell line", PromptText.display("<bash-input>git status -sb</bash-input>") == "! git status -sb")
        check("an empty command tag is not a prompt", PromptText.display("<command-name></command-name>") == nil && PromptText.display("<bash-input> </bash-input>") == nil)
        check("a typed prompt is kept and trimmed", PromptText.display("  Fix the retry in sync.swift\n") == "Fix the retry in sync.swift")
        check("a typed prompt that mentions a tag later is kept", PromptText.display("Why does <task-notification> show up in my cards?") == "Why does <task-notification> show up in my cards?")
        check("a blank prompt is not a prompt", PromptText.display("") == nil && PromptText.display(" \n\t") == nil)
    }

    private static func checkPromptOnStore(_ engine: Engine) async {
        let store = await loadedStore(engine)
        func line(_ session: String) -> String? { store.cards.first { $0.sessionKey?.sessionId == session }?.promptLine }
        func prompt(_ text: String, _ session: String = "pt1") {
            store.apply(hook(.userPromptSubmit(prompt: text), session: session, host: nil, pane: nil, iterm: "w0t0p0:P", cwd: "/work/pt"))
        }
        prompt("Retrigger #166 please")
        check("a typed prompt becomes the card's You line", line("pt1") == "Retrigger #166 please")
        let before = store.cards.first { $0.sessionKey?.sessionId == "pt1" }?.status
        prompt("<task-notification><task-id>x1</task-id><tool-use-id>t1</tool-use-id></task-notification>")
        check("a task notification keeps the previous real prompt", line("pt1") == "Retrigger #166 please", "\(String(describing: line("pt1")))")
        check("a task notification still moves the session to working", store.cards.first { $0.sessionKey?.sessionId == "pt1" }?.status == before, "\(String(describing: before))")
        prompt("<system-reminder>Plan mode is active.</system-reminder>")
        check("a system reminder keeps the previous real prompt", line("pt1") == "Retrigger #166 please")
        prompt("<command-message>review</command-message>\n<command-name>/review</command-name>\n<command-args>42</command-args>")
        check("a slash command becomes the You line", line("pt1") == "/review 42", "\(String(describing: line("pt1")))")
        prompt("<bash-input>ls</bash-input>")
        check("a bash command becomes the You line", line("pt1") == "! ls")
        prompt("<task-notification><task-id>y</task-id></task-notification>", "pt2")
        check("a first prompt that is a notification leaves no You line", line("pt2") == nil)
        store.apply(hook(.sessionStart(source: "clear"), session: "pt1", host: nil, pane: nil, iterm: "w0t0p0:P", cwd: "/work/pt"))
        check("a SessionStart still clears the prompt", line("pt1") == nil)
    }

    private static func checkHoverClose() {
        let t0 = Date(timeIntervalSinceReferenceDate: 1_000)
        func at(_ seconds: Double) -> Date { t0.addingTimeInterval(seconds) }
        func close(_ crossings: [HoverClose.Crossing], delay: Double = 6, untouchedDelay: Double = 6) -> Date? {
            HoverClose(openedAt: t0, delay: delay, crossings: crossings, untouchedDelay: untouchedDelay).closeTime
        }
        check("a pointer that never comes in closes the panel one untouched delay after it opens", close([], delay: 6, untouchedDelay: 60) == at(60))
        check("a hovered then left panel closes one leave delay after the pointer leaves", close([.init(at: at(2), inside: true), .init(at: at(9), inside: false)], delay: 6, untouchedDelay: 60) == at(15))
        check("the leave delay is the configured one", close([.init(at: at(2), inside: true), .init(at: at(4), inside: false)], delay: 20) == at(24))
        check("a default HoverClose closes one untouched delay after it opens", HoverClose(openedAt: t0, delay: 6).closeTime == at(6))
        check("a pointer inside keeps the panel", close([.init(at: at(2), inside: true)]) == nil)
        check("a pointer that left closes one delay after it left", close([.init(at: at(2), inside: true), .init(at: at(9), inside: false)]) == at(15))
        check("coming back in cancels the close", close([.init(at: at(2), inside: true), .init(at: at(9), inside: false), .init(at: at(12), inside: true)]) == nil)
        check("leaving again restarts the delay from the last exit",
              close([.init(at: at(1), inside: true), .init(at: at(3), inside: false), .init(at: at(5), inside: true), .init(at: at(30), inside: false)], delay: 3) == at(33))
        var hover = HoverClose(openedAt: t0, delay: 6)
        check("a sample outside before any entry adds no crossing", !hover.sample(inside: false, at: at(0.5)) && hover.crossings.isEmpty && hover.closeTime == at(6))
        check("the first sample inside reports an entry", hover.sample(inside: true, at: at(1)) && hover.closeTime == nil)
        check("repeated samples inside add nothing and report no new entry", !hover.sample(inside: true, at: at(1.5)) && hover.crossings.count == 1)
        check("a sample outside after being inside records the exit", !hover.sample(inside: false, at: at(4)) && hover.closeTime == at(10))
    }

    private static func checkOutsideClick() {
        func elsewhere(auto: Bool, touched: Bool, asking: Bool) -> OutsideClick {
            OutsideClick.decide(onStatusItem: false, autoOpened: auto, touched: touched, asking: asking)
        }
        check("a click outside a panel opened by hand closes it", elsewhere(auto: false, touched: false, asking: false) == .close)
        check("a click outside a panel opened by hand closes it even with an ask held", elsewhere(auto: false, touched: false, asking: true) == .close)
        check("a click outside an untouched auto-opened done panel closes it", elsewhere(auto: true, touched: false, asking: false) == .close)
        check("a click outside a touched auto-opened panel closes it", elsewhere(auto: true, touched: true, asking: false) == .close && elsewhere(auto: true, touched: true, asking: true) == .close)
        check("a click outside an untouched auto-opened ask keeps it for the answer", elsewhere(auto: true, touched: false, asking: true) == .keepForHeldAsk)
        let flags = [false, true]
        check("a click on the status item never closes the panel itself, so the toggle runs once",
              flags.allSatisfy { auto in flags.allSatisfy { touched in flags.allSatisfy { asking in
                  OutsideClick.decide(onStatusItem: true, autoOpened: auto, touched: touched, asking: asking) == .keepForStatusItem
              } } })
    }

    private static func checkAutoOpenFocus(_ engine: Engine) async {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(item) }
        guard let button = item.button else { return check("a status item gives the panel a button to open from", false) }
        button.title = "VJ"
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.contentViewController = FirstMouseHostingController(rootView: PanelView(store: await loadedStore(engine)))
        defer { popover.close() }
        if NSApp.isActive { NSApp.deactivate() }
        check("the focus check starts with another app in front", !NSApp.isActive)
        PanelFocus.leave.show(popover, relativeTo: button.bounds, of: button)
        let window = popover.contentViewController?.view.window
        check("an auto-opened panel shows from the status item", popover.isShown && window != nil)
        check("an auto-opened panel does not become the key window", window?.isKeyWindow == false, "first responder \(String(describing: window?.firstResponder))")
        check("an auto-opened panel leaves the app inactive", !NSApp.isActive)
    }

    private static func checkOutsideClickWindows() {
        final class Box: NSViewController {
            override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80)) }
        }
        func popover(on view: NSView) -> NSPopover {
            let popover = NSPopover()
            popover.animates = false
            popover.contentViewController = Box()
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
            return popover
        }
        func offscreen(_ x: CGFloat) -> NSWindow {
            let window = NSWindow(contentRect: NSRect(x: x, y: -10_000, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.orderFrontRegardless()
            return window
        }
        let anchor = offscreen(-10_000), other = offscreen(-9_000)
        let panel = popover(on: anchor.contentView!)
        let nested = popover(on: panel.contentViewController!.view)
        defer { nested.close(); panel.close(); anchor.orderOut(nil); other.orderOut(nil) }
        guard let panelWindow = panel.contentViewController?.view.window, let nestedWindow = nested.contentViewController?.view.window else {
            check("the outside-click fixture shows a panel and a nested popover", false)
            return
        }
        check("a click in the panel counts as inside", OutsideClick.isPanel(panelWindow, panel: panelWindow))
        check("a click in a popover shown from the panel counts as inside", OutsideClick.isPanel(nestedWindow, panel: panelWindow))
        check("a click in another window of the app counts as outside", !OutsideClick.isPanel(other, panel: panelWindow))
        check("a click on the panel's anchor counts as outside", !OutsideClick.isPanel(anchor, panel: panelWindow))
    }

    private static func checkCloseDelaySetting() {
        SelfTestDefaults.withTestDefaults("close-delay") { defaults in
            check("the close delay offers 3, 6, 10, 20 and 30 seconds and defaults to 6", AttentionPolicy.closeDelays == [3, 6, 10, 20, 30] && AttentionPolicy().closeDelay == 6 && AttentionPolicy(defaults: defaults).closeDelay == 6)
            defaults.set(20.0, forKey: AttentionPolicy.closeDelayKey)
            check("a stored close delay is used", AttentionPolicy(defaults: defaults).closeDelay == 20)
            defaults.set(7.0, forKey: AttentionPolicy.closeDelayKey)
            check("a stored delay that is not an option falls back to 6", AttentionPolicy(defaults: defaults).closeDelay == 6)
            check("the untouched close delay offers 3, 6, 10, 20, 30 and 60 seconds", AttentionPolicy.untouchedDelays == [3, 6, 10, 20, 30, 60])
            check("the untouched close delay defaults to 6", AttentionPolicy().untouchedDelay == 6 && AttentionPolicy(defaults: defaults).untouchedDelay == 6)
            defaults.set(60.0, forKey: AttentionPolicy.untouchedDelayKey)
            check("a stored untouched close delay is used", AttentionPolicy(defaults: defaults).untouchedDelay == 60)
            defaults.set(7.0, forKey: AttentionPolicy.untouchedDelayKey)
            check("a stored untouched delay that is not an option falls back to 6", AttentionPolicy(defaults: defaults).untouchedDelay == 6)
        }
    }

    private static func checkExpansion(_ engine: Engine) async {
        let store = await loadedStore(engine)
        store.apply(hook(.stop(lastAssistantMessage: "First done."), session: "e1", pane: "%3"))
        store.apply(hook(.stop(lastAssistantMessage: "Second done."), session: "e2", pane: "%0"))
        store.resetForOpen()
        func id(_ session: String) -> SessionCard.ID? { store.cards.first { $0.sessionKey?.sessionId == session }?.id }
        guard let first = id("e1"), let second = id("e2") else { check("the expansion fixture has two done cards", false); return }
        check("a manual open starts with every card collapsed", store.expanded.isEmpty)
        store.selection = first
        store.moveSelection(1)
        check("selecting and moving never expand a card", store.expanded.isEmpty)
        store.toggleExpanded(first)
        store.toggleExpanded(second)
        check("expansion is per card", store.expanded == [first, second])
        store.selection = nil
        check("clearing the selection leaves expansion alone", store.expanded == [first, second])
        store.toggleExpanded(first)
        check("toggling a card collapses it alone", store.expanded == [second])
        guard let key = store.cards.first(where: { $0.id == first })?.sessionKey else { check("the first card has a session key", false); return }
        store.select(key)
        check("selecting a card for an ask leaves expansion alone", store.expanded == [second] && store.selection == first)
        store.select(key, expand: true)
        check("a done auto-open expands the finished card and collapses the others", store.expanded == [first])
        store.resetForOpen()
        check("opening the panel again starts collapsed", store.expanded.isEmpty)
        store.toggleExpanded(second)
        store.setPanelVisible(true)
        check("showing the panel keeps expansion", store.expanded == [second])
        store.setPanelVisible(false)
        check("closing the panel clears expansion", store.expanded.isEmpty)
    }
}
