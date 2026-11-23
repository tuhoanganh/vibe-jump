import Foundation
import SwiftUI

enum ReplyBlock: Equatable {
    case paragraph(String)
    case heading(level: Int, text: String)
    /// Nested items carry two leading spaces per nesting level; read them with `ReplyMarkdown.listLevel`.
    case list(ordered: Bool, items: [String])
    case code(language: String?, text: String)
    case table(header: [String], rows: [[String]])
    case quote(String)
    case rule
}

enum ReplyMarkdown {
    static func blocks(_ text: String) -> [ReplyBlock] {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var out: [ReplyBlock] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if isBlank(line) { i += 1; continue }
            if let fence = fenceOpen(line) {
                var body: [String] = []
                i += 1
                while i < lines.count, !closesFence(lines[i], fence) { body.append(lines[i]); i += 1 }
                i += 1
                out.append(.code(language: fence.language, text: body.joined(separator: "\n")))
            } else if let heading = heading(line) {
                out.append(.heading(level: heading.level, text: heading.text))
                i += 1
            } else if let table = table(lines, at: i) {
                out.append(.table(header: table.header, rows: table.rows))
                i = table.next
            } else if isRule(line) {
                out.append(.rule)
                i += 1
            } else if isQuote(line) {
                var body: [String] = []
                while i < lines.count, isQuote(lines[i]) { body.append(quoteText(lines[i])); i += 1 }
                out.append(.quote(body.joined(separator: "\n")))
            } else if let first = listItem(line) {
                let list = list(lines, at: i, first: first)
                out.append(.list(ordered: first.ordered, items: list.items))
                i = list.next
            } else {
                var body = [line.trimmingCharacters(in: .whitespaces)]
                i += 1
                while i < lines.count, !isBlank(lines[i]), !startsBlock(lines, at: i) {
                    body.append(lines[i].trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                out.append(.paragraph(body.joined(separator: "\n")))
            }
        }
        return out
    }

    static func listLevel(_ item: String) -> (level: Int, text: String) {
        let spaces = item.prefix { $0 == " " }.count
        return (spaces / 2, String(item.dropFirst(spaces)))
    }

    static func listMarkers(_ items: [String], ordered: Bool) -> [String] {
        var counters: [Int: Int] = [:]
        return items.map { item in
            let level = listLevel(item).level
            counters = counters.filter { $0.key <= level }
            counters[level, default: 0] += 1
            return ordered ? "\(counters[level] ?? 1)." : (level == 0 ? "•" : "◦")
        }
    }

    static func inline(_ raw: String) -> AttributedString {
        var text = (try? AttributedString(markdown: raw, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(raw)
        linkBareURLs(&text)
        var code: [Range<AttributedString.Index>] = []
        var links: [Range<AttributedString.Index>] = []
        for run in text.runs {
            if run.inlinePresentationIntent?.contains(.code) == true { code.append(run.range) }
            if run.link != nil { links.append(run.range) }
        }
        for range in code {
            text[range].font = .system(.callout, design: .monospaced)
            text[range].backgroundColor = Color.primary.opacity(0.1)
        }
        for range in links { text[range].foregroundColor = .accentColor }
        return text
    }

    // MARK: Blocks

    private struct Fence { let char: Character; let count: Int; let language: String? }

    private static func isBlank(_ line: String) -> Bool { line.allSatisfy { $0 == " " || $0 == "\t" } }

    private static func indent(_ line: String) -> Int {
        var width = 0
        for c in line {
            if c == " " { width += 1 } else if c == "\t" { width += 4 } else { break }
        }
        return width
    }

    private static func fenceOpen(_ line: String) -> Fence? {
        guard indent(line) <= 3 else { return nil }
        let t = line.trimmingCharacters(in: .whitespaces)
        guard let c = t.first, c == "`" || c == "~" else { return nil }
        let count = t.prefix { $0 == c }.count
        guard count >= 3 else { return nil }
        let info = t.dropFirst(count).trimmingCharacters(in: .whitespaces)
        if c == "`", info.contains("`") { return nil }
        return Fence(char: c, count: count, language: info.split(separator: " ").first.map(String.init))
    }

    private static func closesFence(_ line: String, _ fence: Fence) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count >= fence.count && t.allSatisfy { $0 == fence.char }
    }

    private static func heading(_ line: String) -> (level: Int, text: String)? {
        guard indent(line) <= 3 else { return nil }
        let t = line.trimmingCharacters(in: .whitespaces)
        let level = t.prefix { $0 == "#" }.count
        guard (1...6).contains(level) else { return nil }
        let rest = t.dropFirst(level)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        if let range = text.range(of: #"(^|\s)#+$"#, options: .regularExpression) { text.removeSubrange(range) }
        return (level, text.trimmingCharacters(in: .whitespaces))
    }

    private static func isRule(_ line: String) -> Bool {
        guard indent(line) <= 3 else { return false }
        let marks = line.filter { $0 != " " && $0 != "\t" }
        guard marks.count >= 3, let c = marks.first, "-*_".contains(c) else { return false }
        return marks.allSatisfy { $0 == c }
    }

    private static func isQuote(_ line: String) -> Bool { indent(line) <= 3 && line.trimmingCharacters(in: .whitespaces).hasPrefix(">") }

    private static func quoteText(_ line: String) -> String {
        var t = Substring(line.trimmingCharacters(in: .whitespaces)).dropFirst()
        if t.first == " " { t = t.dropFirst() }
        return String(t)
    }

    private struct Item { let indent: Int; let ordered: Bool; let text: String }

    private static func listItem(_ line: String) -> Item? {
        let width = indent(line)
        let t = line.trimmingCharacters(in: .whitespaces)
        if let c = t.first, "-*+".contains(c), t.dropFirst().first == " " || t.count == 1 {
            return Item(indent: width, ordered: false, text: t.dropFirst().trimmingCharacters(in: .whitespaces))
        }
        let digits = t.prefix { $0.isASCII && $0.isNumber }
        guard (1...9).contains(digits.count) else { return nil }
        let rest = t.dropFirst(digits.count)
        guard let mark = rest.first, mark == "." || mark == ")", rest.dropFirst().first == " " || rest.count == 1 else { return nil }
        return Item(indent: width, ordered: true, text: rest.dropFirst().trimmingCharacters(in: .whitespaces))
    }

    private static func list(_ lines: [String], at start: Int, first: Item) -> (items: [String], next: Int) {
        var items: [String] = []
        var stack: [Int] = []
        var i = start
        while i < lines.count {
            let line = lines[i]
            if isBlank(line) {
                var k = i
                while k < lines.count, isBlank(lines[k]) { k += 1 }
                guard k < lines.count, !isRule(lines[k]), let next = listItem(lines[k]), next.ordered == first.ordered || next.indent > first.indent else { break }
                i = k
                continue
            }
            if !isRule(line), let item = listItem(line) {
                if item.ordered != first.ordered, item.indent <= first.indent { break }
                while let last = stack.last, last > item.indent { stack.removeLast() }
                if stack.last.map({ $0 < item.indent }) ?? true { stack.append(item.indent) }
                items.append(String(repeating: "  ", count: stack.count - 1) + item.text)
            } else if indent(line) > 0, !items.isEmpty {
                items[items.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
            i += 1
        }
        return (items, i)
    }

    private static func startsBlock(_ lines: [String], at i: Int) -> Bool {
        let line = lines[i]
        return fenceOpen(line) != nil || heading(line) != nil || isRule(line) || isQuote(line)
            || listItem(line) != nil || table(lines, at: i) != nil
    }

    // MARK: Tables

    private static func table(_ lines: [String], at start: Int) -> (header: [String], rows: [[String]], next: Int)? {
        guard start + 1 < lines.count, lines[start].contains("|"), lines[start + 1].contains("|") else { return nil }
        let separator = splitRow(lines[start + 1])
        let header = splitRow(lines[start])
        guard header.count == separator.count, separator.allSatisfy(isSeparatorCell) else { return nil }
        var rows: [[String]] = []
        var i = start + 2
        while i < lines.count, !isBlank(lines[i]), lines[i].contains("|"), fenceOpen(lines[i]) == nil {
            var cells = Array(splitRow(lines[i]).prefix(header.count))
            while cells.count < header.count { cells.append("") }
            rows.append(cells)
            i += 1
        }
        return (header, rows, i)
    }

    private static func isSeparatorCell(_ cell: String) -> Bool {
        var t = Substring(cell)
        if t.first == ":" { t = t.dropFirst() }
        if t.last == ":" { t = t.dropLast() }
        return !t.isEmpty && t.allSatisfy { $0 == "-" }
    }

    private static func splitRow(_ line: String) -> [String] {
        let t = line.trimmingCharacters(in: .whitespaces)
        let chars = Array(t)
        var cells: [String] = []
        var current = ""
        var inCode = false
        var k = 0
        while k < chars.count {
            let c = chars[k]
            if c == "\\", k + 1 < chars.count, chars[k + 1] == "|" {
                current.append("|")
                k += 2
                continue
            }
            if c == "`" { inCode.toggle() }
            if c == "|", !inCode {
                cells.append(current)
                current = ""
            } else {
                current.append(c)
            }
            k += 1
        }
        cells.append(current)
        if t.hasPrefix("|"), cells.count > 1 { cells.removeFirst() }
        if t.hasSuffix("|"), !t.hasSuffix("\\|"), cells.count > 1, cells.last?.isEmpty == true { cells.removeLast() }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // MARK: Inline

    private static let bareURL = try? NSRegularExpression(pattern: #"https?://[^\s<>"]+"#)

    private static func linkBareURLs(_ text: inout AttributedString) {
        let string = String(text.characters)
        guard let regex = bareURL else { return }
        var found: [(offset: Int, length: Int, url: URL)] = []
        for match in regex.matches(in: string, range: NSRange(string.startIndex..., in: string)) {
            guard let range = Range(match.range, in: string) else { continue }
            var url = string[range]
            while let last = url.last, ".,;:!?'\"]".contains(last) || (last == ")" && url.filter { $0 == "(" }.count < url.filter { $0 == ")" }.count) {
                url = url.dropLast()
            }
            guard let target = URL(string: String(url)) else { continue }
            let offset = string.distance(from: string.startIndex, to: url.startIndex)
            let start = text.characters.index(text.startIndex, offsetBy: offset)
            let end = text.characters.index(start, offsetBy: url.count)
            let plain = text[start..<end].runs.allSatisfy { $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }
            if plain { found.append((offset, url.count, target)) }
        }
        for item in found {
            let start = text.characters.index(text.startIndex, offsetBy: item.offset)
            text[start..<text.characters.index(start, offsetBy: item.length)].link = item.url
        }
    }
}

struct ReplyMarkdownView: View {
    let blocks: [ReplyBlock]

    init(text: String) { blocks = ReplyMarkdown.blocks(text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in blockView(block) }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }

    @ViewBuilder private func blockView(_ block: ReplyBlock) -> some View {
        switch block {
        case .paragraph(let text):
            inlineText(text)
        case .heading(let level, let text):
            Text(ReplyMarkdown.inline(text))
                .font(level == 1 ? .title3 : level == 2 ? .headline : .callout)
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
        case .list(let ordered, let items):
            listView(ordered: ordered, items: items)
        case .code(_, let text):
            ScrollView(.horizontal) {
                Text(text)
                    .font(.system(.caption, design: .monospaced))
                    .fixedSize()
                    .padding(8)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.07)))
        case .table(let header, let rows):
            tableView(header: header, rows: rows)
        case .quote(let text):
            HStack(spacing: 8) {
                Rectangle().fill(Color.secondary.opacity(0.5)).frame(width: 3)
                inlineText(text).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .rule:
            Divider()
        }
    }

    private func inlineText(_ raw: String) -> some View {
        Text(ReplyMarkdown.inline(raw))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func listView(ordered: Bool, items: [String]) -> some View {
        let markers = ReplyMarkdown.listMarkers(items, ordered: ordered)
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(items.indices, id: \.self) { k in
                let item = ReplyMarkdown.listLevel(items[k])
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(markers[k])
                        .foregroundStyle(.secondary)
                        .frame(minWidth: ordered ? 20 : 10, alignment: .trailing)
                    inlineText(item.text)
                }
                .padding(.leading, CGFloat(item.level) * 16)
            }
        }
    }

    private func tableView(header: [String], rows: [[String]]) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(header.indices, id: \.self) { c in
                    // A cell keeps its own height, so fill the row height or a one-line header leaves a gap beside a wrapped one.
                    cell(header[c], header: true)
                        .frame(maxHeight: .infinity, alignment: .topLeading)
                        .background(Color.primary.opacity(0.08))
                        .reportFrame("table-header:\(c)")
                }
            }
            ForEach(rows.indices, id: \.self) { r in
                Divider()
                GridRow {
                    ForEach(rows[r].indices, id: \.self) { c in cell(rows[r][c], header: false) }
                }
            }
        }
    }

    private func cell(_ raw: String, header: Bool) -> some View {
        Text(ReplyMarkdown.inline(raw))
            .fontWeight(header ? .semibold : nil)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .fixedSize(horizontal: false, vertical: true)
    }
}
