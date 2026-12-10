import Foundation

/// Turns a Markdown reply into Telegram HTML parts. Tags are free, so the 4096 limit counts UTF-16 units of the
/// visible text after tags are removed. A part that ends inside a tag closes it, and the next part reopens it.
enum TelegramHTML {
    static let limit = 4096

    private struct Tag: Equatable {
        let open: String
        let close: String
    }

    private struct Atom {
        /// Unescaped; the renderer escapes it, so a hard cut never lands inside an entity.
        let text: String
        let stack: [Tag]

        var visible: Int { text.utf16.count }
    }

    static func parts(_ markdown: String) -> [String] {
        pack(blocks(ReplyMarkdown.blocks(markdown)))
    }

    // MARK: Blocks

    private static func blocks(_ blocks: [ReplyBlock]) -> [[Atom]] {
        blocks.compactMap(block)
    }

    private static func block(_ block: ReplyBlock) -> [Atom]? {
        switch block {
        case .paragraph(let text):
            return inlineAtoms(text, stack: [])
        case .heading(_, let text):
            return inlineAtoms(text, stack: [Tag(open: "<b>", close: "</b>")])
        case .list(let ordered, let items):
            var atoms: [Atom] = []
            for (index, (marker, item)) in zip(listMarkers(items, ordered: ordered), items).enumerated() {
                let level = ReplyMarkdown.listLevel(item).level
                atoms.append(Atom(text: String(repeating: "  ", count: level) + marker + " ", stack: []))
                atoms += inlineAtoms(ReplyMarkdown.listLevel(item).text, stack: [])
                if index < items.count - 1 { atoms.append(Atom(text: "\n", stack: [])) }
            }
            return atoms.isEmpty ? nil : atoms
        case .code(let language, let text):
            guard !text.isEmpty else { return nil }
            let languageClass = language.map { " class=\"language-\(escapeAttribute($0))\"" } ?? ""
            let stack = [Tag(open: "<pre><code\(languageClass)>", close: "</code></pre>")]
            let lines = text.components(separatedBy: "\n")
            return lines.enumerated().map { index, line in
                Atom(text: index == lines.count - 1 ? line : line + "\n", stack: stack)
            }
        case .table(let header, let rows):
            return tableAtoms(header: header, rows: rows)
        case .quote(let text):
            return inlineAtoms(text, stack: [Tag(open: "<blockquote>", close: "</blockquote>")])
        case .rule:
            return [Atom(text: String(repeating: "─", count: 10), stack: [])]
        }
    }

    private static func listMarkers(_ items: [String], ordered: Bool) -> [String] {
        ReplyMarkdown.listMarkers(items, ordered: ordered).map { ordered ? $0 : "•" }
    }

    private static func tableAtoms(header: [String], rows: [[String]]) -> [Atom] {
        let all = [header] + rows
        let plain = all.map { row in row.map { String(ReplyMarkdown.inline($0).characters) } }
        let widths = (0..<header.count).map { column in
            plain.map { $0[column].unicodeScalars.count }.max() ?? 0
        }
        func gridLine(_ row: [String]) -> String {
            zip(row, widths).map { cell, width in
                cell + String(repeating: " ", count: max(0, width - cell.unicodeScalars.count))
            }
            .joined(separator: " | ")
        }
        let grid = [gridLine(plain[0]), widths.map { String(repeating: "-", count: $0) }.joined(separator: " | ")]
            + plain.dropFirst().map(gridLine)
        let longest = grid.map { $0.unicodeScalars.count }.max() ?? 0
        guard !rows.isEmpty, longest > 34 else {
            let stack = [Tag(open: "<pre>", close: "</pre>")]
            return grid.enumerated().map { index, text in
                Atom(text: index == grid.count - 1 ? text : text + "\n", stack: stack)
            }
        }
        var atoms: [Atom] = []
        for (rowIndex, row) in rows.enumerated() {
            var lines: [[Atom]] = [inlineAtoms(row[0], stack: [Tag(open: "<b>", close: "</b>")])]
            for column in 1..<header.count where !plain[rowIndex + 1][column].isEmpty {
                let prefix = plain[0][column].isEmpty ? "" : plain[0][column] + ": "
                lines.append([Atom(text: prefix, stack: [])] + inlineAtoms(row[column], stack: []))
            }
            for (lineIndex, line) in lines.enumerated() {
                if rowIndex > 0 || lineIndex > 0 {
                    atoms.append(Atom(text: lineIndex == 0 ? "\n\n" : "\n", stack: []))
                }
                atoms += line
            }
        }
        return atoms
    }

    // MARK: Inline

    private static func inlineAtoms(_ raw: String, stack: [Tag]) -> [Atom] {
        let parsed = ReplyMarkdown.inline(raw)
        var atoms: [Atom] = []
        for run in parsed.runs {
            var tags: [Tag] = []
            if let link = run.link, let href = allowedLink(link) {
                tags.append(Tag(open: "<a href=\"\(escapeAttribute(href))\">", close: "</a>"))
            }
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) { tags.append(Tag(open: "<b>", close: "</b>")) }
            if intent.contains(.emphasized) { tags.append(Tag(open: "<i>", close: "</i>")) }
            if intent.contains(.strikethrough) { tags.append(Tag(open: "<s>", close: "</s>")) }
            if intent.contains(.code) { tags.append(Tag(open: "<code>", close: "</code>")) }
            atoms += lineAtoms(String(parsed[run.range].characters), stack: stack + tags)
        }
        return atoms
    }

    private static let linkSchemes: Set<String> = ["http", "https", "tg", "mailto"]

    private static func allowedLink(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), linkSchemes.contains(scheme) else { return nil }
        return url.absoluteString
    }

    /// One atom per line, with the line break kept on the line it ends so a split falls between lines.
    private static func lineAtoms(_ text: String, stack: [Tag]) -> [Atom] {
        guard !text.isEmpty else { return [] }
        var atoms: [Atom] = []
        var line = ""
        for character in text {
            line.append(character)
            if character == "\n" {
                atoms.append(Atom(text: line, stack: stack))
                line = ""
            }
        }
        if !line.isEmpty { atoms.append(Atom(text: line, stack: stack)) }
        return atoms
    }

    // MARK: Packing

    private static func pack(_ blocks: [[Atom]]) -> [String] {
        var parts: [[Atom]] = []
        var current: [Atom] = []
        var currentVisible = 0
        let gap = [Atom(text: "\n\n", stack: [])]

        func flush() {
            guard !current.isEmpty else { return }
            parts.append(current)
            current = []
            currentVisible = 0
        }
        func add(_ atoms: [Atom]) {
            let visible = atoms.reduce(0) { $0 + $1.visible }
            if !current.isEmpty && currentVisible + 2 + visible > limit { flush() }
            if !current.isEmpty {
                current += gap
                currentVisible += 2
            }
            current += atoms
            currentVisible += visible
        }

        for block in blocks {
            let visible = block.reduce(0) { $0 + $1.visible }
            guard visible > 0 else { continue }
            if visible <= limit {
                add(block)
            } else {
                flush()
                for chunk in split(block) { add(chunk) }
            }
        }
        flush()
        return parts.map(render)
    }

    private static func split(_ atoms: [Atom]) -> [[Atom]] {
        var chunks: [[Atom]] = []
        var current: [Atom] = []
        var visible = 0

        func flush() {
            guard !current.isEmpty else { return }
            chunks.append(current)
            current = []
            visible = 0
        }

        for atom in atoms {
            if atom.visible > limit {
                let scalars = Array(atom.text.unicodeScalars)
                var index = 0
                while index < scalars.count {
                    if visible == limit { flush() }
                    let (piece, consumed) = take(scalars[index...], utf16: limit - visible)
                    if consumed == 0 {
                        flush()
                        continue
                    }
                    current.append(Atom(text: piece, stack: atom.stack))
                    visible += piece.utf16.count
                    index += consumed
                }
                continue
            }
            if visible + atom.visible > limit { flush() }
            current.append(atom)
            visible += atom.visible
        }
        flush()
        return chunks
    }

    private static func take(_ scalars: ArraySlice<Unicode.Scalar>, utf16: Int) -> (String, Int) {
        var width = 0
        var consumed = 0
        for scalar in scalars {
            let size = scalar.value > 0xFFFF ? 2 : 1
            if width + size > utf16 { break }
            width += size
            consumed += 1
        }
        return (String(String.UnicodeScalarView(scalars.prefix(consumed))), consumed)
    }

    // MARK: Rendering

    private static func render(_ atoms: [Atom]) -> String {
        var out = ""
        var open: [Tag] = []
        for atom in atoms {
            var common = 0
            while common < open.count, common < atom.stack.count, open[common] == atom.stack[common] { common += 1 }
            for tag in open[common...].reversed() { out += tag.close }
            for tag in atom.stack[common...] { out += tag.open }
            open = atom.stack
            out += escape(atom.text)
        }
        for tag in open.reversed() { out += tag.close }
        return out
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func escapeAttribute(_ text: String) -> String {
        escape(text).replacingOccurrences(of: "\"", with: "&quot;")
    }
}
