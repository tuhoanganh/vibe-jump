import Foundation

enum ReplySummary {
    static let cap = 600

    static func text(for phase: SessionPhase) -> String? {
        if case .done(let message) = phase { text(message) } else { nil }
    }

    static func text(_ raw: String?) -> String? {
        var prose: [Substring] = [], detail: [Substring] = []
        var inFence = false
        for line in (raw ?? "").split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                inFence.toggle()
            } else if inFence {
                detail.append(line)
            } else if trimmed.hasPrefix("|") {
                if let row = tableRow(trimmed) { detail.append(row) }
            } else {
                prose.append(stripMarker(line))
            }
        }
        let proseLines = prose.map(tidy).filter { !$0.isEmpty }
        let lines = proseLines.isEmpty ? detail.map(tidy).filter { !$0.isEmpty } : proseLines
        var flat = ""
        for line in lines {
            if let last = flat.last { flat += ".!?:;,…".contains(last) ? " " : " · " }
            flat += line
        }
        if flat.isEmpty { return nil }
        if flat.count <= cap { return flat }
        let head = flat.prefix(cap)
        return (head.lastIndex(of: " ").map { String(head[..<$0]) } ?? String(head)) + "…"
    }

    private static func tableRow(_ line: String) -> Substring? {
        if line.allSatisfy({ "|-: ".contains($0) }) { return nil }
        let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return Substring(cells.joined(separator: ", "))
    }

    private static func tidy(_ line: Substring) -> String {
        line.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func stripMarker(_ line: Substring) -> Substring {
        var rest = line.drop { $0 == " " || $0 == "\t" }
        if rest.hasPrefix("#") {
            let hashes = rest.prefix { $0 == "#" }
            let after = rest.dropFirst(hashes.count)
            if after.first == " " { return after }
        }
        if let first = rest.first, "-*+>".contains(first), rest.dropFirst().first == " " {
            rest = rest.dropFirst(2)
        } else {
            let digits = rest.prefix { $0.isNumber }
            if !digits.isEmpty, rest.dropFirst(digits.count).hasPrefix(". ") { rest = rest.dropFirst(digits.count + 2) }
        }
        return rest
    }
}
