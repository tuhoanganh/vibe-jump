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

/// One attributed string for the whole reply, so a selection can run across every block. Table cells are TextKit 1 table blocks.
enum ReplyText {
    private static let baseBody = TypeRole.body.size
    private static let baseCode = TypeRole.code.size
    private static let baseTitle3 = NSFont.preferredFont(forTextStyle: .title3).pointSize
    private static let baseHeadline = NSFont.preferredFont(forTextStyle: .headline).pointSize

    static func attributed(_ blocks: [ReplyBlock], scale: CGFloat = 1) -> NSAttributedString {
        let body = baseBody * scale
        let codeSize = baseCode * scale
        let out = NSMutableAttributedString()
        for (index, block) in blocks.enumerated() {
            var heading = false
            if case .heading = block { heading = true }
            if index > 0 { space(out, by: 8 + (heading ? 2 : 0)) }
            switch block {
            case .paragraph(let text):
                append(inline(text, body: body), to: out, style: style())
            case .heading(let level, let text):
                let size = level == 1 ? baseTitle3 * scale : level == 2 ? baseHeadline * scale : body
                let line = style()
                if index == 0 { line.paragraphSpacingBefore = 2 }
                append(inline(text, body: body, size: size, weight: .semibold), to: out, style: line)
            case .list(let ordered, let items):
                for (k, marker) in ReplyMarkdown.listMarkers(items, ordered: ordered).enumerated() {
                    let item = ReplyMarkdown.listLevel(items[k])
                    let mark = NSAttributedString(string: marker, attributes: [.font: NSFont.systemFont(ofSize: body), .foregroundColor: NSColor.secondaryLabelColor])
                    let markWidth = ceil(mark.size().width)
                    let column = CGFloat(item.level) * 16 + max(ordered ? 20 : 10, markWidth)
                    let line = style()
                    line.firstLineHeadIndent = column - markWidth
                    line.headIndent = column + 6
                    line.tabStops = [NSTextTab(textAlignment: .left, location: column + 6)]
                    if k > 0 { line.paragraphSpacingBefore = 3 }
                    let content = NSMutableAttributedString(attributedString: mark)
                    content.append(NSAttributedString(string: "\t"))
                    content.append(inline(item.text, body: body))
                    append(content, to: out, style: line)
                }
            case .code(_, let text):
                let block = RoundedTextBlock()
                block.backgroundColor = faded(.labelColor, 0.07)
                block.setWidth(8, type: .absoluteValueType, for: .padding)
                let code = NSAttributedString(string: text, attributes: [.font: NSFont.monospacedSystemFont(ofSize: codeSize, weight: .regular), .foregroundColor: NSColor.labelColor])
                append(code, to: out, style: style(in: block))
            case .table(let header, let rows):
                let table = NSTextTable()
                table.numberOfColumns = header.count
                table.layoutAlgorithm = .fixedLayoutAlgorithm
                table.collapsesBorders = true
                table.setValue(100, type: .percentageValueType, for: .width)
                for (r, cells) in ([header] + rows).enumerated() {
                    for (c, cell) in cells.enumerated() {
                        let block = NSTextTableBlock(table: table, startingRow: r, rowSpan: 1, startingColumn: c, columnSpan: 1)
                        block.setWidth(0, type: .absoluteValueType, for: .padding, edge: .minX)
                        block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .maxX)
                        block.setWidth(r == 0 ? 4 : 5, type: .absoluteValueType, for: .padding, edge: .minY)
                        block.setWidth(r == 0 ? 4 : 5, type: .absoluteValueType, for: .padding, edge: .maxY)
                        if r < rows.count {
                            block.setWidth(1, type: .absoluteValueType, for: .border, edge: .maxY)
                            block.setBorderColor(.separatorColor, for: .maxY)
                        }
                        let content = r == 0
                            ? inline(cell, body: body - 2, weight: .semibold, color: .secondaryLabelColor)
                            : inline(cell, body: body - 1)
                        append(content, to: out, style: style(in: block))
                    }
                }
            case .quote(let text):
                let block = NSTextBlock()
                block.setWidth(3, type: .absoluteValueType, for: .border, edge: .minX)
                block.setBorderColor(faded(.secondaryLabelColor, 0.5), for: .minX)
                block.setWidth(8, type: .absoluteValueType, for: .padding, edge: .minX)
                append(inline(text, body: body, color: .secondaryLabelColor), to: out, style: style(in: block))
            case .rule:
                let block = NSTextBlock()
                block.setWidth(1, type: .absoluteValueType, for: .border, edge: .minY)
                block.setBorderColor(.separatorColor, for: .minY)
                let line = style(in: block)
                line.maximumLineHeight = 0.01
                append(NSAttributedString(), to: out, style: line)
            }
        }
        if out.string.hasSuffix("\n") { out.deleteCharacters(in: NSRange(location: out.length - 1, length: 1)) }
        return out
    }

    /// Plain text for the clipboard: the cells of a table row are joined by tabs, one row per line.
    static func plain(_ text: NSAttributedString) -> String {
        var lines: [String] = []
        var row: (table: NSTextTable, index: Int)?
        let string = text.string as NSString
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: .byParagraphs) { paragraph, _, enclosing, _ in
            let style = text.attribute(.paragraphStyle, at: enclosing.location, effectiveRange: nil) as? NSParagraphStyle
            let cell = style?.textBlocks.last as? NSTextTableBlock
            if let cell, let row, row.table === cell.table, row.index == cell.startingRow {
                lines[lines.count - 1] += "\t" + (paragraph ?? "")
            } else {
                lines.append(paragraph ?? "")
            }
            row = cell.map { ($0.table, $0.startingRow) }
        }
        return lines.joined(separator: "\n")
    }

    private static func style(in block: NSTextBlock? = nil) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        if let block {
            if !(block is NSTextTableBlock) { block.setValue(100, type: .percentageValueType, for: .width) }
            style.textBlocks = [block]
        }
        return style
    }

    private static func append(_ content: NSAttributedString, to out: NSMutableAttributedString, style: NSParagraphStyle) {
        let start = out.length
        out.append(content)
        let font = content.length > 0 ? content.attribute(.font, at: content.length - 1, effectiveRange: nil) : nil
        out.append(NSAttributedString(string: "\n", attributes: font.map { [.font: $0] } ?? [:]))
        out.addAttribute(.paragraphStyle, value: style.copy(), range: NSRange(location: start, length: out.length - start))
    }

    /// The gap between blocks goes below the upper block. TextKit 1 narrows a table that has a top margin and ignores its bottom margin, so below a table the last cell grows its row instead.
    private static func space(_ out: NSMutableAttributedString, by gap: CGFloat) {
        let last = (out.string as NSString).paragraphRange(for: NSRange(location: out.length - 1, length: 0))
        let current = out.attribute(.paragraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle ?? NSParagraphStyle()
        if let cell = current.textBlocks.first as? NSTextTableBlock {
            cell.setWidth(cell.width(for: .padding, edge: .maxY) + gap, type: .absoluteValueType, for: .padding, edge: .maxY)
            return
        }
        if let block = current.textBlocks.first {
            block.setWidth(gap, type: .absoluteValueType, for: .margin, edge: .maxY)
            return
        }
        let spaced = current.mutableCopy() as! NSMutableParagraphStyle
        spaced.paragraphSpacing = gap
        out.addAttribute(.paragraphStyle, value: spaced, range: last)
    }

    /// SwiftUI's `Color.primary.opacity(_:)`: a system color resolved for the appearance it is drawn in, then faded.
    private static func faded(_ base: NSColor, _ opacity: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var color = base
            appearance.performAsCurrentDrawingAppearance {
                let resolved = base.usingColorSpace(.sRGB) ?? base
                color = resolved.withAlphaComponent(resolved.alphaComponent * opacity)
            }
            return color
        }
    }

    /// Text draws at `size`, which defaults to `body`. Code always draws a step under `body`, so a heading's code matches the paragraphs around it.
    static func inline(_ raw: String, body: CGFloat = baseBody, size: CGFloat? = nil, weight: NSFont.Weight = .regular,
                       color: NSColor = .labelColor) -> NSAttributedString {
        let size = size ?? body
        let parsed = ReplyMarkdown.inline(raw)
        let out = NSMutableAttributedString()
        for run in parsed.runs {
            let intent = run.inlinePresentationIntent ?? []
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color]
            if intent.contains(.code) {
                attributes[.font] = NSFont.monospacedSystemFont(ofSize: body - 1, weight: weight)
                attributes[.foregroundColor] = inlineCodeText
                attributes[.replyInlineCode] = inlineCodeFill
            } else {
                var font = NSFont.systemFont(ofSize: size, weight: intent.contains(.stronglyEmphasized) ? .bold : weight)
                if intent.contains(.emphasized) { font = NSFont(descriptor: font.fontDescriptor.withSymbolicTraits(.italic), size: size) ?? font }
                attributes[.font] = font
            }
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = run.link { attributes[.link] = link }
            let start = out.length
            out.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
            if intent.contains(.code), out.length > start, let font = attributes[.font] as? NSFont { padChip(out, span: NSRange(location: start, length: out.length - start), font: font) }
        }
        return out
    }

    static let chipRadius: CGFloat = 4

    /// Half the gap GitHub leaves around an inline code chip. It is kerned onto the character before the span and onto the span's own last character, so the chip never touches a glyph and the copied text keeps no padding characters.
    static func chipPadding(for font: NSFont) -> CGFloat { (font.pointSize * 0.3).rounded() }

    private static func padChip(_ out: NSMutableAttributedString, span: NSRange, font: NSFont) {
        let pad = chipPadding(for: font)
        out.addAttribute(.kern, value: pad, range: NSRange(location: span.upperBound - 1, length: 1))
        if span.location > 0 { out.addAttribute(.kern, value: pad, range: NSRange(location: span.location - 1, length: 1)) }
    }

    /// Pure black at low alpha, so the chip darkens whatever surface it is drawn on. A fixed gray was nearly the same luminance as the panel's own mid-gray, so the chip was invisible against it.
    static let inlineCodeFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.24)
            : NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.10)
    }

    /// Tuned to contrast against the composited chip fill in either appearance.
    static let inlineCodeText = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 255 / 255, green: 210 / 255, blue: 176 / 255, alpha: 1)
            : NSColor(srgbRed: 140 / 255, green: 63 / 255, blue: 22 / 255, alpha: 1)
    }
}

extension NSAttributedString.Key {
    /// The chip fill of an inline code span. `ReplyLayoutManager` draws it; `.backgroundColor` would fill a wrapped span to the right margin.
    static let replyInlineCode = NSAttributedString.Key("replyInlineCode")
}

/// Inline code chips, one per line fragment so a wrapped span stays tight to its glyphs.
final class ReplyLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
        guard let storage = textStorage else { return }
        storage.enumerateAttribute(.replyInlineCode, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let fill = value as? NSColor else { return }
            let glyphs = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard NSIntersectionRange(glyphs, glyphsToShow).length > 0 else { return }
            fill.setFill()
            for chip in self.chips(forGlyphRange: glyphs) {
                NSBezierPath(roundedRect: chip.offsetBy(dx: origin.x, dy: origin.y), xRadius: ReplyText.chipRadius, yRadius: ReplyText.chipRadius).fill()
            }
        }
    }

    /// The trailing padding rides in the last glyph's kern, so it is already inside the bounding rect. The leading padding rides in the kern of the character before the span, which a continuation fragment does not have, so it is clamped to the line.
    func chips(forGlyphRange glyphs: NSRange) -> [NSRect] {
        guard let storage = textStorage, glyphs.length > 0 else { return [] }
        let characters = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let pad = (storage.attribute(.font, at: characters.location, effectiveRange: nil) as? NSFont).map(ReplyText.chipPadding) ?? 0
        var rects: [NSRect] = []
        enumerateLineFragments(forGlyphRange: glyphs) { _, used, container, line, _ in
            let part = NSIntersectionRange(glyphs, line)
            guard part.length > 0 else { return }
            let box = self.boundingRect(forGlyphRange: part, in: container)
            let left = max(used.minX, box.minX - pad)
            rects.append(NSRect(x: left, y: used.minY + 1, width: box.maxX - left, height: used.height - 2))
        }
        return rects
    }
}

/// NSTextBlock fills a square background; code blocks get rounded corners inside their margins.
private final class RoundedTextBlock: NSTextBlock {
    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView, characterRange charRange: NSRange, layoutManager: NSLayoutManager) {
        guard let backgroundColor else { return }
        let rect = NSRect(x: frameRect.minX, y: frameRect.minY + width(for: .margin, edge: .minY),
                          width: frameRect.width, height: frameRect.height - width(for: .margin, edge: .minY) - width(for: .margin, edge: .maxY))
        backgroundColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
    }
}

/// The expanded reply as one selectable text view: a drag or Command-A selects across paragraphs, lists, code and tables.
struct ReplyMarkdownView: NSViewRepresentable {
    let text: String

    @Environment(\.panelTheme) private var theme

    func makeNSView(context: Context) -> ReplyTextView { ReplyTextView() }

    func updateNSView(_ view: ReplyTextView, context: Context) {
        view.linkTextAttributes = [.foregroundColor: theme.accent.nsColor, .cursor: NSCursor.pointingHand]
        guard view.markdown != text || view.scale != theme.textSize.scale else { return }
        view.markdown = text
        view.scale = theme.textSize.scale
        view.textStorage?.setAttributedString(ReplyText.attributed(ReplyMarkdown.blocks(text), scale: theme.textSize.scale))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: ReplyTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: view.height(forWidth: width))
    }
}

/// TextKit 1, which lays out table blocks. A second layout manager on the same storage measures heights for SwiftUI without disturbing the shown layout.
final class ReplyTextView: NSTextView {
    var markdown: String?
    var scale: CGFloat = 1
    private let measure = NSLayoutManager()
    private let measureContainer = NSTextContainer()

    init() {
        let storage = NSTextStorage()
        let layout = ReplyLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        measureContainer.lineFragmentPadding = 0
        measure.addTextContainer(measureContainer)
        storage.addLayoutManager(measure)
        super.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor, .cursor: NSCursor.pointingHand]
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func height(forWidth width: CGFloat) -> CGFloat {
        measureContainer.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        measure.ensureLayout(for: measureContainer)
        return ceil(measure.usedRect(for: measureContainer).height)
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard type == .string, let storage = textStorage else { return super.writeSelection(to: pboard, type: type) }
        return pboard.setString(ReplyText.plain(storage.attributedSubstring(from: selectedRange())), forType: .string)
    }
}
