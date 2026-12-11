import Foundation

enum QuestionChoice: Equatable {
    case options([String])
    case text(String)
}

extension AskedQuestion {
    /// The text Claude receives for this question, or nil when the choice does not fit it.
    func answer(_ choice: QuestionChoice) -> String? {
        switch choice {
        case .text(let raw):
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .options(let picked):
            let known = Set(options.map(\.label))
            let wanted = Set(picked)
            guard !wanted.isEmpty, wanted.isSubset(of: known), multiSelect || wanted.count == 1 else { return nil }
            var seen = Set<String>()
            let ordered = options.map(\.label).filter { wanted.contains($0) && seen.insert($0).inserted }
            return ordered.joined(separator: QuestionAsk.multiSelectSeparator)
        }
    }
}

extension QuestionAsk {
    static let multiSelectSeparator = ", "

    func reply(choices: [QuestionChoice]) -> HookReply? {
        guard choices.count == questions.count, case .object(let input) = tool.input else { return nil }
        var answers: [String: JSONValue] = [:]
        for (question, choice) in zip(questions, choices) {
            guard let text = question.answer(choice) else { return nil }
            answers[question.question] = .string(text)
        }
        var updated = input
        updated["answers"] = .object(answers)
        let body: JSONValue = .object(["hookSpecificOutput": .object([
            "hookEventName": .string("PermissionRequest"),
            "decision": .object(["behavior": .string("allow"), "updatedInput": .object(updated)]),
        ])])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(body)).map(HookReply.json)
    }
}

struct QuestionDraft: Equatable {
    let multi: [Bool]
    private(set) var picks: [Set<String>]
    private(set) var text: [String]
    private(set) var page: Int

    init(multi: [Bool], picks: [Set<String>]? = nil, text: [String]? = nil, page: Int = 0) {
        self.multi = multi
        self.picks = picks ?? Array(repeating: [], count: multi.count)
        self.text = text ?? Array(repeating: "", count: multi.count)
        self.page = min(max(page, 0), multi.count - 1)
    }

    init(ask: QuestionAsk, picks: [Set<String>]? = nil, text: [String]? = nil, page: Int = 0) {
        self.init(multi: ask.questions.map(\.multiSelect), picks: picks, text: text, page: page)
    }

    var count: Int { multi.count }
    var isFirst: Bool { page == 0 }
    var isLast: Bool { page == count - 1 }
    var isComplete: Bool { (0..<count).allSatisfy(isAnswered) }
    var canNext: Bool { !isLast && isAnswered(page) }

    func isAnswered(_ index: Int) -> Bool { hasText(index) || !picks[index].isEmpty }
    func isPicked(_ label: String) -> Bool { picks[page].contains(label) }
    func hasText(_ index: Int) -> Bool { !text[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    mutating func pick(_ label: String) {
        text[page] = ""
        if multi[page] {
            if picks[page].remove(label) == nil { picks[page].insert(label) }
        } else {
            picks[page] = [label]
            if !isLast { page += 1 }
        }
    }

    mutating func setText(_ value: String) {
        text[page] = value
        if hasText(page) { picks[page] = [] }
    }

    mutating func next() { if canNext { page += 1 } }
    mutating func back() { if !isFirst { page -= 1 } }

    /// Return in the field: moves on from a non-last page and asks the caller to send from the last one.
    mutating func confirm() -> Bool {
        if isLast { return isComplete }
        next()
        return false
    }

    func choices() -> [QuestionChoice] {
        (0..<count).map { hasText($0) ? .text(text[$0]) : .options(Array(picks[$0])) }
    }
}

enum AnswerKeys {
    static func fieldOwns(keyCode: UInt16, typing: Bool) -> Bool {
        typing && [36, 76, 125, 126].contains(keyCode)
    }
}
