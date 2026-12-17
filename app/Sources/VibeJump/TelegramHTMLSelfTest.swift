import Foundation

extension SelfTest {
    static func checkTelegramHTML() {
        checkHTMLUnits()
        writeHTMLGolden()
        writeEchoGolden()
    }

    private static func echoCases() -> [(String, String)] {
        [
            ("short", "hello"),
            ("escape", "a < b & c\nd"),
            ("split", String(repeating: "x", count: 5000)),
        ]
    }

    private static func htmlCases() -> [(String, String)] {
        [
            ("plain-escape", plainEscape),
            ("inline-marks", inlineMarks),
            ("lists", lists),
            ("quote-heading", quoteHeading),
            ("table", table),
            ("table-wide", tableWide),
            ("table-narrow", tableNarrow),
            ("table-one-column", tableOneColumn),
            ("table-wide-split", tableWideSplit()),
            ("code-fence", codeFence),
            ("code-split", codeSplit()),
            ("hard-cut", hardCut()),
            ("mixed-long", mixedLong()),
            ("empty", ""),
            ("whitespace", "  \n\t\n  "),
        ]
    }

    private static let plainEscape = """
    Shipping & handling: a < b, c > d, and "quoted" text.
    Literal \\*stars\\* stay text.
    """

    private static let inlineMarks = """
    Use **bold**, *italic*, _underscored_, and `inline <code> & stuff` here.
    A [good link](https://example.com/a?b=1&c=2), a [bad link](javascript:void), and a [tg link](tg://resolve?domain=test).
    A bare URL https://example.com/x?y=1. and <https://example.com/auto>.
    Struck ~~gone~~ text, ***both*** marks, and **[a bold link](https://example.com/b)**.
    A [wiki link](https://en.wikipedia.org/wiki/Foo_(bar)) and a [mail](mailto:a@b.com).
    """

    private static let lists = """
    Shopping:
    - milk
    - eggs
      - brown
      - white
    - bread

    1. First
    2. Second
       1. Nested one
       2. Nested two
    3. Third
    """

    private static let quoteHeading = """
    # Release status

    ## Steps

    > The mirror lags by about ten minutes,
    > so links may 404 at first.

    ---
    """

    private static let table = """
    | Job | Result | Duration |
    |---|---|---|
    | lint | ✅ pass | 12 s |
    | tests | **412** passed | 3 min |
    | docs | skipped | |
    """

    private static let tableWide = """
    | Suite | Passed | Before |
    |---|---|---|
    | Swift | 2145 | 2102 (S3.1 added 41, S1.4 added 2) |
    | pyz | **116** | 113 |
    | `engine` | 96 | 95 |
    | escape | 9 | 8 < 10 & ok |
    | install | 9 |  |
    """

    private static let tableNarrow = """
    | Step | Owner |
    |---|---|
    | build | Mac |
    | test | VM |
    """

    private static let tableOneColumn = """
    | Change |
    |---|
    | Permission messages now use buttons, and the first answer wins. |
    | Subagent rows stay visible between turns instead of going blank. |
    """

    private static func tableWideSplit() -> String {
        let rows = (1...120).map { "| row \($0) | 2145 | 2102 (S3.1 added 41, S1.4 added 2) |" }
        return "| Suite | Passed | Before |\n|---|---|---|\n" + rows.joined(separator: "\n")
    }

    private static let codeFence = """
    Run this:

    ```sh
    make release VERSION=2.0.0
    echo "<done> & shipped"
    ```

    Done.
    """

    private static func codeSplit() -> String {
        let lines = (0..<140).map { String(format: "def probe_%03d(x):\n    return x + %d", $0, $0) }
        return "```python\n" + lines.joined(separator: "\n") + "\n```"
    }

    private static func hardCut() -> String {
        "**" + String(repeating: "việt 🔌 ", count: 999) + "việt 🔌**"
    }

    private static func mixedLong() -> String {
        let vietnamese = "Kết nối USB-C trên TV Samsung qua cổng HDMI và cách khắc phục lỗi không nhận tín hiệu. "
        let paragraph = String(repeating: vietnamese, count: 90)
        let emoji = "Trạng thái: ✅ 🔌 📺 👨‍👩‍👧‍👦 đã xong."
        let code = (0..<40).map { "hàng_\($0) = \"giá trị \($0)\"  # ổn định" }.joined(separator: "\n")
        return "# Báo cáo\n\n\(paragraph)\n\n\(emoji)\n\n- mục một\n- mục hai\n  - mục con\n\n"
            + "```python\n\(code)\n```\n\nKết thúc."
    }

    private static func checkHTMLUnits() {
        check("telegram html: empty input gives no parts", TelegramHTML.parts("").isEmpty)
        check("telegram html: whitespace-only input gives no parts", TelegramHTML.parts("  \n\t\n  ").isEmpty)

        let exact = String(repeating: "a", count: TelegramHTML.limit)
        let exactParts = TelegramHTML.parts(exact)
        check("telegram html: exactly 4096 visible is one part",
              exactParts.count == 1 && visible(exactParts[0]) == TelegramHTML.limit, "\(exactParts.map(visible))")

        check("telegram html: a rule is a horizontal line",
              TelegramHTML.parts("---") == [String(repeating: "─", count: 10)])

        let over = TelegramHTML.parts(String(repeating: "a", count: TelegramHTML.limit + 1))
        check("telegram html: 4097 visible is two parts", over.count == 2, "\(over.count)")
        check("telegram html: the hard cut keeps every part in the limit",
              over.allSatisfy { visible($0) <= TelegramHTML.limit && visible($0) > 0 }, "\(over.map(visible))")

        for (name, markdown) in htmlCases() {
            let parts = TelegramHTML.parts(markdown)
            check("telegram html \(name): every part is within 4096 visible and in order",
                  parts.allSatisfy { visible($0) <= TelegramHTML.limit && visible($0) > 0 }, "\(parts.map(visible))")
            check("telegram html \(name): every part is balanced", parts.allSatisfy(balanced))
            if name == "code-split" {
                check("telegram html code-split: each part closes and reopens the fence with its language",
                      parts.count > 1
                        && parts.allSatisfy { $0.hasPrefix("<pre><code class=\"language-python\">") && $0.hasSuffix("</code></pre>") },
                      "\(parts.count) parts")
            }
            if name == "hard-cut" {
                check("telegram html hard-cut: the bold run closes and reopens at the scalar cut",
                      parts.count == 2 && parts[0].hasPrefix("<b>") && parts[0].hasSuffix("</b>")
                        && parts[1].hasPrefix("<b>"), "\(parts.map(visible))")
            }
            if name == "mixed-long" {
                check("telegram html mixed-long: over 9000 visible characters in several parts",
                      parts.count > 2 && parts.reduce(0) { $0 + visible($1) } > 9000,
                      "\(parts.count) parts, \(parts.map(visible))")
            }
        }
    }

    private static func writeHTMLGolden() {
        guard let engine = ProcessInfo.processInfo.environment["VIBE_JUMP_ENGINE"] else { return }
        let outDir = URL(fileURLWithPath: engine).deletingLastPathComponent().appendingPathComponent("bridge-golden/html")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let cases = htmlCases()
        var written = 0
        for (name, markdown) in cases {
            let document: [String: Any] = ["markdown": markdown, "parts": TelegramHTML.parts(markdown)]
            do {
                let data = try JSONSerialization.data(withJSONObject: document,
                                                      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("\(name).json"), options: .atomic)
                written += 1
            } catch {
                check("telegram html golden \(name)", false, "\(error)")
            }
        }
        check("telegram html golden writes one file per case", written == cases.count, "wrote \(written) of \(cases.count)")
    }

    /// The prompt echo's exact HTML, so the Remote Machine bridge's formatter is held to the same output.
    private static func writeEchoGolden() {
        guard let engine = ProcessInfo.processInfo.environment["VIBE_JUMP_ENGINE"] else { return }
        let outDir = URL(fileURLWithPath: engine).deletingLastPathComponent().appendingPathComponent("bridge-golden/echo")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        let cases = echoCases()
        var written = 0
        for (name, prompt) in cases {
            let document: [String: Any] = ["prompt": prompt, "parts": PromptEchoes.htmlParts(prompt)]
            do {
                let data = try JSONSerialization.data(withJSONObject: document,
                                                      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
                try (data + Data("\n".utf8)).write(to: outDir.appendingPathComponent("\(name).json"), options: .atomic)
                written += 1
            } catch {
                check("telegram echo golden \(name)", false, "\(error)")
            }
        }
        check("telegram echo golden writes one file per case", written == cases.count, "wrote \(written) of \(cases.count)")
    }

    /// UTF-16 units of the text Telegram shows, after tags are removed and entities are decoded.
    static func visible(_ part: String) -> Int {
        let stripped = part.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        let decoded = stripped
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
        return decoded.utf16.count
    }

    static func balanced(_ part: String) -> Bool {
        let allowed: Set<String> = ["b", "i", "s", "code", "pre", "a", "blockquote"]
        var stack: [String] = []
        var index = part.startIndex
        while let open = part[index...].firstIndex(of: "<") {
            guard let close = part[open...].firstIndex(of: ">") else { return false }
            let tag = part[part.index(after: open)..<close]
            index = part.index(after: close)
            if tag.hasPrefix("/") {
                guard stack.last == String(tag.dropFirst()) else { return false }
                stack.removeLast()
            } else {
                guard let name = tag.split(separator: " ").first, allowed.contains(String(name)) else { return false }
                stack.append(String(name))
            }
        }
        return stack.isEmpty
    }
}
