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

    static let paneTextLimit = 500
    static let paneTextRule = "A typed answer can't start with / or ! and must fit in \(paneTextLimit) characters."

    /// What answer.py takes on stdin to answer this set in a Remote Machine pane: the questions as the dialog shows them and each
    /// answer as option indexes or one line of text. Nil when a choice does not fit, or a typed answer is one answer.py
    /// refuses to paste. The Remote Machine bridge builds the same request (bridge-golden/asks/question.json).
    func paneRequest(choices: [QuestionChoice]) -> Data? {
        guard choices.count == questions.count else { return nil }
        var answers: [JSONValue] = []
        for (question, choice) in zip(questions, choices) {
            switch choice {
            case .text(let raw):
                guard let text = Self.paneText(raw) else { return nil }
                answers.append(.object(["text": .string(text)]))
            case .options(let picked):
                let labels = question.options.map(\.label)
                let indexes = labels.indices.filter { picked.contains(labels[$0]) }
                guard question.answer(choice) != nil, !indexes.isEmpty else { return nil }
                answers.append(.object(["options": .array(indexes.map { .number(Double($0)) })]))
            }
        }
        let wire: [JSONValue] = questions.map { question in
            .object(["question": .string(question.question), "header": .string(question.header ?? ""),
                     "options": .array(question.options.map { .string($0.label) }), "multiSelect": .bool(question.multiSelect)])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try? encoder.encode(JSONValue.object(["questions": .array(wire), "answers": .array(answers)]))
    }

    /// answer.py's free_text: control and format characters become spaces and runs of whitespace one space.
    static func paneText(_ raw: String) -> String? {
        let blanked = String(String.UnicodeScalarView(raw.unicodeScalars.map { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator: " "
            default: scalar
            }
        }))
        let text = blanked.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let first = text.first, text.unicodeScalars.count <= paneTextLimit, first != "/", first != "!" else { return nil }
        return text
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
