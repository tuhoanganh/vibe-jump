import AppKit
import Foundation
import SwiftUI

extension SelfTest {
    private static let markdownSample = """
    CI on #166 now passes all 15 jobs, so the PR is waiting only on human approvals: the base branch `main` requires 3, including a code owner.

    This was attempt 3 of run 123: https://github.com/example/charts/actions/runs/123. `release_charts` was skipped; that job only runs after a merge.

    | Job | Last attempt | This run |
    |---|---|---|
    | `test_api` | failed on a TLS error | ✅ 14 minutes (fix from Example_Utils #29) |
    | `install_db_on_vm` | failed after about 2.5 hours (API server down) | ✅ **12 minutes** (fix from example_charts #134) |
    | `test_db` | skipped | ✅ |
    | web, worker, radius | ✅ | ✅ |
    """

    private static let wrappingHeader = """
    | Stage | Result of the last attempt | `max_retries` | Duration of this run |
    |---|---|---|---|
    | `unit_tests` | failed on a timeout | 2 | ✅ 4 minutes |
    """

    static let inlineCodeSample = """
    **Changes made outside the playbook:**

    Your global current-context is now `tu.hoang-itim-10.98.99.104`. It was `tu.hoang-nmaa-10.98.99.107`. The three overlays left in `/tmp` are `svtech-itim-production-overlay-vars.yml` (mode 600) and `.env.local`.

    - `k8s_itim_mariadb_single.yml` leaves `registry.http_secret` and `mariadb_root_password` empty.
    - `k8s_private_registry_helm` waits about 5 minutes for a `seaweedfs` namespace.

    | Gap | Owner |
    |---|---|
    | syncthing refers to a `ghcr-pull-secret` that does not exist in the `registry` namespace | `itim chart` |
    """

    private static let everyBlock = """
    # Release status

    The pipeline is green. Read the **notes** and the *summary* before you merge, or open [the run](https://example.com/run).

    ## Steps

    1. Tag the build
    2. Publish the package
      - upload the archive
      - update the index
    3. Announce it

    ### Caveats

    > The mirror lags by about ten minutes,
    > so links may 404 at first.

    ---

    ```sh
    make release VERSION=2.0.0 CHANNEL=stable SIGN=1 NOTARIZE=1 UPLOAD=1 MIRRORS=all
    ```

    | Check | State |
    |---|---|
    | lint | ✅ |
    | tests | ✅ `412` passed |
    """

    static func checkReplyMarkdown() async {
        checkMarkdownBlocks()
        checkMarkdownInline()
        await checkMarkdownRender()
    }

    private static func checkMarkdownBlocks() {
        func blocks(_ text: String) -> [ReplyBlock] { ReplyMarkdown.blocks(text) }

        let sample = blocks(markdownSample)
        check("the sample parses into two paragraphs and a table", sample.count == 3, "\(sample.count)")
        if sample.count == 3 {
            check("the first paragraph keeps its inline code marks",
                  sample[0] == .paragraph("CI on #166 now passes all 15 jobs, so the PR is waiting only on human approvals: the base branch `main` requires 3, including a code owner."))
            check("the second paragraph keeps the link and the code span", {
                guard case .paragraph(let text) = sample[1] else { return false }
                return text.contains("https://github.com/example/charts/actions/runs/123.") && text.contains("`release_charts`")
            }())
            check("the table has the three header cells", {
                guard case .table(let header, _) = sample[2] else { return false }
                return header == ["Job", "Last attempt", "This run"]
            }())
            check("the table has four rows of three cells", {
                guard case .table(_, let rows) = sample[2] else { return false }
                return rows.count == 4 && rows.allSatisfy { $0.count == 3 }
            }())
            check("table cells keep emoji, bold and parentheses", {
                guard case .table(_, let rows) = sample[2] else { return false }
                return rows[1] == ["`install_db_on_vm`", "failed after about 2.5 hours (API server down)", "✅ **12 minutes** (fix from example_charts #134)"]
                    && rows[3] == ["web, worker, radius", "✅", "✅"]
            }())
        }

        check("an unclosed fence runs to the end", blocks("Run:\n\n```sh\nswift build\nswift test") == [.paragraph("Run:"), .code(language: "sh", text: "swift build\nswift test")])
        check("a closed fence ends before the next paragraph and has no language when none is given",
              blocks("```\na\n\nb\n```\nafter") == [.code(language: nil, text: "a\n\nb"), .paragraph("after")])
        check("a table separator with alignment colons is accepted", blocks("| a | b |\n|:--|--:|\n| 1 | 2 |") == [.table(header: ["a", "b"], rows: [["1", "2"]])])
        check("a table without outer pipes is accepted", blocks("a | b\n--- | ---\n1 | 2") == [.table(header: ["a", "b"], rows: [["1", "2"]])])
        check("an escaped pipe and a pipe inside backticks stay in their cell",
              blocks("| a | b |\n|---|---|\n| x \\| y | `p | q` |") == [.table(header: ["a", "b"], rows: [["x | y", "`p | q`"]])])
        check("a row with missing cells is padded and extra cells are dropped",
              blocks("| a | b | c |\n|---|---|---|\n| 1 |\n| 1 | 2 | 3 | 4 |") == [.table(header: ["a", "b", "c"], rows: [["1", "", ""], ["1", "2", "3"]])])
        check("a table ends at a blank line", blocks("| a |\n|---|\n| 1 |\n\ntext") == [.table(header: ["a"], rows: [["1"]]), .paragraph("text")])
        check("a list followed by a paragraph gives two blocks",
              blocks("- one\n- two\n* three\n\nDone.") == [.list(ordered: false, items: ["one", "two", "three"]), .paragraph("Done.")])
        check("an ordered list keeps its items", blocks("1. a\n2. b\n10) c") == [.list(ordered: true, items: ["a", "b", "c"])])
        check("nested items carry an indent level", {
            let result = blocks("- a\n  - b\n    - c\n- d")
            guard case .list(_, let items) = result.first else { return false }
            return items.map { ReplyMarkdown.listLevel($0).level } == [0, 1, 2, 0] && items.map { ReplyMarkdown.listLevel($0).text } == ["a", "b", "c", "d"]
        }())
        check("ordered markers restart under a new parent", ReplyMarkdown.listMarkers(["a", "  b", "  c", "d", "  e"], ordered: true) == ["1.", "1.", "2.", "2.", "1."])
        check("a wrapped list item continues the previous item", blocks("- one\n  more\n- two") == [.list(ordered: false, items: ["one more", "two"])])
        check("headings of levels 1 to 3 are parsed with closing hashes removed",
              blocks("# One\n## Two ##\n### Three") == [.heading(level: 1, text: "One"), .heading(level: 2, text: "Two"), .heading(level: 3, text: "Three")])
        check("a hash without a space is a paragraph", blocks("#tag") == [.paragraph("#tag")])
        check("a rule between paragraphs is a rule, not a table", blocks("a\n\n---\n\nb") == [.paragraph("a"), .rule, .paragraph("b")])
        check("a rule right after a text line without a pipe splits the paragraph", blocks("a\n---\nb") == [.paragraph("a"), .rule, .paragraph("b")])
        check("a table separator is not a rule when it follows a header row", blocks("a | b\n---|---\n1 | 2") == [.table(header: ["a", "b"], rows: [["1", "2"]])])
        check("a spaced star line is a rule", blocks("* * *") == [.rule])
        check("quote lines join into one quote", blocks("> a\n> b\n\nc") == [.quote("a\nb"), .paragraph("c")])
        check("CRLF input parses like LF", blocks("# T\r\n\r\n- a\r\n- b\r\n\r\ntext\r\nmore") == [.heading(level: 1, text: "T"), .list(ordered: false, items: ["a", "b"]), .paragraph("text\nmore")])
        check("empty and whitespace-only input give no blocks", blocks("").isEmpty && blocks(" \n\t\n").isEmpty)
        check("plain text gives one paragraph", blocks("Just a sentence.") == [.paragraph("Just a sentence.")])
        check("lines of one paragraph join with a soft break", blocks("one\ntwo\n\nthree") == [.paragraph("one\ntwo"), .paragraph("three")])
    }

    private static func checkMarkdownInline() {
        let code = ReplyMarkdown.inline("see `main` now")
        let codeRuns = code.runs.filter { $0.inlinePresentationIntent?.contains(.code) == true }
        check("backticks give one code run with the code text", codeRuns.count == 1 && String(code[codeRuns[0].range].characters) == "main")
        let shown = ReplyText.inline("see `main` now", size: 12)
        let codeFont = shown.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
        func resolved(_ color: NSColor?, dark: Bool) -> NSColor? {
            var out: NSColor?
            NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance { out = color?.usingColorSpace(.sRGB) }
            return out
        }
        func matches(_ color: NSColor?, _ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> Bool {
            guard let c = color else { return false }
            return abs(c.redComponent - r) < 0.01 && abs(c.greenComponent - g) < 0.01
                && abs(c.blueComponent - b) < 0.01 && abs(c.alphaComponent - a) < 0.01
        }
        let chipFill = shown.attribute(.replyInlineCode, at: 4, effectiveRange: nil) as? NSColor
        let codeText = shown.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? NSColor
        check("the code run shows in a monospaced font on a chip fill", chipFill != nil && codeFont?.isFixedPitch == true,
              "\(String(describing: codeFont))")
        check("inline code text and fill resolve to the style D values in dark appearance",
              matches(resolved(chipFill, dark: true), 0, 0, 0, 0.24)
                && matches(resolved(codeText, dark: true), 1, 210 / 255, 176 / 255, 1),
              "fill \(String(describing: resolved(chipFill, dark: true))), text \(String(describing: resolved(codeText, dark: true)))")
        check("inline code text and fill resolve to the style D values in light appearance",
              matches(resolved(chipFill, dark: false), 0, 0, 0, 0.10)
                && matches(resolved(codeText, dark: false), 140 / 255, 63 / 255, 22 / 255, 1),
              "fill \(String(describing: resolved(chipFill, dark: false))), text \(String(describing: resolved(codeText, dark: false)))")
        check("the inline code font draws one point under the 13-point body", codeFont?.pointSize == 12, "\(String(describing: codeFont?.pointSize))")
        check("the plain run keeps the label color, so the warm code text applies only to inline code", {
            let plain = resolved(shown.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, dark: true)
            let label = resolved(NSColor.labelColor, dark: true)
            return plain != nil && label != nil
                && matches(plain, label!.redComponent, label!.greenComponent, label!.blueComponent, label!.alphaComponent)
        }())
        check("the code run draws no square background", shown.attribute(.backgroundColor, at: 4, effectiveRange: nil) == nil)
        let pad = codeFont.map(ReplyText.chipPadding) ?? 0
        check("the chip padding is kerned onto the characters around the span, not inserted as text",
              String(shown.string) == "see main now" && pad > 0
                && shown.attribute(.kern, at: 3, effectiveRange: nil) as? CGFloat == pad
                && shown.attribute(.kern, at: 7, effectiveRange: nil) as? CGFloat == pad
                && shown.attribute(.kern, at: 5, effectiveRange: nil) == nil,
              "pad \(pad), string \(shown.string.debugDescription)")

        let explicit = ReplyMarkdown.inline("open [the run](https://github.com/example/charts/actions/runs/123) please")
        let link = explicit.runs.first { $0.link != nil }
        check("a markdown link keeps its URL and text", link?.link?.absoluteString == "https://github.com/example/charts/actions/runs/123" && link.map { String(explicit[$0.range].characters) } == "the run")

        let bare = ReplyMarkdown.inline("Run: https://github.com/example/charts/actions/runs/123.")
        let bareRun = bare.runs.first { $0.link != nil }
        check("a bare URL becomes a link without the trailing period",
              bareRun?.link?.absoluteString == "https://github.com/example/charts/actions/runs/123" && String(bare.characters).hasSuffix("123."))
        let inCode = ReplyMarkdown.inline("`https://example.com/x`")
        check("a URL inside a code span is not linked", inCode.runs.allSatisfy { $0.link == nil })
        let bold = ReplyMarkdown.inline("a **b** c")
        check("bold gives a strong run", bold.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        check("spaces around marks are preserved", String(ReplyMarkdown.inline("a  **b**  c").characters) == "a  b  c")
        check("an unmatched mark falls back to plain text", String(ReplyMarkdown.inline("5 * 3 and `open").characters).contains("5"))
    }

    private static func checkMarkdownRender() async {
        func render(_ width: CGFloat, dark: Bool, text: String? = nil, background: NSColor = .windowBackgroundColor) async -> (window: NSWindow, hosting: NSView, size: CGSize) {
            let hosting = NSHostingView(rootView: ReplyMarkdownView(text: text ?? markdownSample)
                .padding(12)
                .frame(width: width)
                .background(Color(nsColor: background))
                .environment(\.colorScheme, dark ? .dark : .light))
            hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = hosting
            for _ in 0..<3 {
                hosting.layoutSubtreeIfNeeded()
                try? await Task.sleep(for: .milliseconds(100))
            }
            let size = hosting.fittingSize
            window.setContentSize(size)
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(100))
            return (window, hosting, size)
        }

        let narrow = await render(520, dark: false)
        let wide = await render(2_000, dark: false)
        check("the sample renders with a height", narrow.size.height > 0, "\(narrow.size)")
        check("the sample fits a 520-point width", narrow.size.width <= 520, "\(narrow.size)")
        check("table cells wrap at 520 points instead of widening the view", narrow.size.height > wide.size.height, "narrow \(narrow.size.height), wide \(wide.size.height)")
        wide.window.orderOut(nil)

        func headerFills(_ text: String) async -> [CGRect] {
            let shot = await render(484, dark: false, text: text)
            defer { shot.window.orderOut(nil) }
            guard let view = findViews(ReplyTextView.self, in: shot.hosting).first, let layout = view.layoutManager, let storage = view.textStorage else { return [] }
            var fills: [Int: CGRect] = [:]
            (storage.string as NSString).enumerateSubstrings(in: NSRange(location: 0, length: storage.length), options: [.byParagraphs, .substringNotRequired]) { _, _, range, _ in
                guard let cell = (storage.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)?.textBlocks.last as? NSTextTableBlock,
                      cell.startingRow == 0 else { return }
                fills[cell.startingColumn] = layout.boundsRect(for: cell, glyphRange: layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil))
            }
            return fills.keys.sorted().compactMap { fills[$0] }
        }
        let fills = await headerFills(wrappingHeader)
        let oneLine = await headerFills("| a | b |\n|---|---|\n| 1 | 2 |").first?.height ?? 0
        check("every header cell fills the whole header row when one header wraps to two lines",
              fills.count == 4 && (fills.map(\.height).max() ?? 0) > oneLine + 8
              && fills.allSatisfy { abs($0.minY - fills[0].minY) < 0.5 && abs($0.height - fills[0].height) < 0.5 },
              "fills \(fills.map { "y \(Int($0.minY)) h \(Int($0.height))" }), one-line header \(Int(oneLine))")

        let spans = await render(520, dark: false, text: inlineCodeSample)
        checkInlineCodeChips(spans.hosting)

        if let dir = ProcessInfo.processInfo.environment["VJ_RENDER_DIR"] {
            let dark = await render(520, dark: true)
            let every = await render(520, dark: false, text: everyBlock), everyDark = await render(520, dark: true, text: everyBlock)
            let rich = await render(520, dark: false, text: richReply), richDark = await render(520, dark: true, text: richReply)
            let spansDark = await render(520, dark: true, text: inlineCodeSample)
            let livePanel = NSColor(srgbRed: 82 / 255, green: 82 / 255, blue: 82 / 255, alpha: 1)
            let spansDarkLive = await render(520, dark: true, text: inlineCodeSample, background: livePanel)
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            for (name, shot) in [("markdown-sample.png", narrow), ("markdown-sample-dark.png", dark), ("markdown-every-block.png", every), ("markdown-every-block-dark.png", everyDark),
                                 ("markdown-rich.png", rich), ("markdown-rich-dark.png", richDark),
                                 ("markdown-inline-code.png", spans), ("markdown-inline-code-dark.png", spansDark),
                                 ("markdown-inline-code-dark-live-gray.png", spansDarkLive)] {
                let rect = NSRect(origin: .zero, size: shot.size)
                guard let rep = shot.hosting.bitmapImageRepForCachingDisplay(in: rect) else { continue }
                shot.hosting.cacheDisplay(in: rect, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
            }
            for shot in [dark, every, everyDark, rich, richDark, spansDark, spansDarkLive] { shot.window.orderOut(nil) }
        }
        spans.window.orderOut(nil)
        narrow.window.orderOut(nil)
    }

    private static let inlineCodePlain = """
    Changes made outside the playbook:
    Your global current-context is now tu.hoang-itim-10.98.99.104. It was tu.hoang-nmaa-10.98.99.107. The three overlays left in /tmp are svtech-itim-production-overlay-vars.yml (mode 600) and .env.local.
    •\tk8s_itim_mariadb_single.yml leaves registry.http_secret and mariadb_root_password empty.
    •\tk8s_private_registry_helm waits about 5 minutes for a seaweedfs namespace.
    Gap\tOwner
    syncthing refers to a ghcr-pull-secret that does not exist in the registry namespace\titim chart
    """

    private static func checkInlineCodeChips(_ hosting: NSView) {
        guard let view = findViews(ReplyTextView.self, in: hosting).first, let layout = view.layoutManager as? ReplyLayoutManager,
              let container = view.textContainer, let storage = view.textStorage else {
            check("the inline code sample renders in a reply text view", false)
            return
        }
        let wrapping = (storage.string as NSString).range(of: "svtech-itim-production-overlay-vars.yml")
        let chips = layout.chips(forGlyphRange: layout.glyphRange(forCharacterRange: wrapping, actualCharacterRange: nil))
        check("a wrapped inline code span draws one chip per line, neither reaching the right margin",
              chips.count == 2 && chips[1].minY > chips[0].minY && chips.allSatisfy { $0.maxX < container.size.width - 12 },
              "container \(Int(container.size.width)) wide, chips \(chips.map { "x \(Int($0.minX))-\(Int($0.maxX)) y \(Int($0.minY))" })")

        view.setSelectedRange(NSRange(location: 0, length: storage.length))
        let board = NSPasteboard(name: NSPasteboard.Name("vj-selftest-chips-\(getpid())"))
        defer { board.releaseGlobally() }
        board.clearContents()
        let wrote = view.writeSelection(to: board, type: .string)
        check("copying a reply with inline code gives the exact source text, with no padding characters",
              wrote && board.string(forType: .string) == inlineCodePlain,
              "copied \(String(describing: board.string(forType: .string)?.debugDescription))")
        view.setSelectedRange(NSRange(location: 0, length: 0))
    }
}
