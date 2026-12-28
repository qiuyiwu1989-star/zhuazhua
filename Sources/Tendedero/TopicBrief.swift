import Foundation

struct BriefLine: Identifiable, Equatable, Sendable {
    let itemID: String
    let text: String
    let source: String
    var id: String { [itemID, source, text].joined(separator: "\n") }
}

/// A topic-scoped reading list of exact excerpts. No generated conclusions or inferred speakers.
struct TopicBrief: Equatable, Sendable {
    let evidence: [BriefLine]
    let alternatives: [BriefLine]
    let questions: [BriefLine]

    private enum Section { case evidence, alternative, question }
    private struct Candidate {
        let line: BriefLine
        let section: Section
        let score: Int
        let key: String
    }

    static func make(items: [LibraryItem], favorites: Set<String>, focus: String = "") -> TopicBrief {
        let terms = focusTerms(String(focus.prefix(120)))
        var pool: [Candidate] = []
        let ranked = items.filter { if case .note(let note) = $0 { return note.deletedAt == nil }; return true }
            .sorted { a, b in
                let sa = favorites.contains(a.id), sb = favorites.contains(b.id)
                if sa != sb { return sa }
                if a.date != b.date { return a.date > b.date }
                return a.id < b.id
            }
        for item in ranked.prefix(160) {
            if Task.isCancelled { break }
            let star = favorites.contains(item.id) ? 20 : 0
            func scan(_ body: String?, source: String, weight: Int = 0, questionsOnly: Bool = false) {
                guard let body, !body.isEmpty else { return }
                for sentence in sentences(body) {
                    let lower = sentence.lowercased()
                    let section = classify(lower)
                    if questionsOnly && section != .question { continue }
                    // Ignore presentation punctuation while preserving signs and decimal points.
                    let key = lower.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                        .filter { $0.isLetter || $0.isNumber || ".+-−=<>%".contains($0) }
                    guard key.count >= (section == .question ? 3 : 4), key.contains(where: \.isLetter) else { continue }
                    let overlap = terms.reduce(0) { $0 + (lower.contains($1) ? 1 : 0) }
                    let quality = (9...95).contains(key.count) ? 3 : 0
                    let line = BriefLine(itemID: item.id, text: sentence, source: source)
                    pool.append(Candidate(line: line, section: section,
                                          score: star + weight + quality + min(overlap, 3) * 5, key: key))
                }
            }
            switch item {
            case .quote(let row):
                scan(row.text, source: row.byline == "摘录" ? "原文摘录" : row.byline, weight: 2)
                scan(row.note, source: "我的批注", weight: 2)
                // An archived prompt can also be a command. Only surface identifiable questions.
                scan(row.context?.question, source: "当时的问题", questionsOnly: true)
            case .picture(let row):
                scan(row.note, source: "图片备注", weight: 1)
                scan(row.ocrText, source: "图片识别文字")
            case .note(let row):
                scan(row.markdown, source: "图文笔记", weight: 1)
            }
        }

        // Stable sorting leaves equal scores in recency and reading order. Prefer distinct items
        // in each section before adding a second excerpt from the same one.
        var seen = Set<String>()
        let unique = pool.sorted { $0.score > $1.score }.filter { seen.insert($0.key).inserted }
        func take(_ section: Section, limit: Int) -> [BriefLine] {
            var lines: [BriefLine] = []
            for perItem in 1...2 {
                for candidate in unique where candidate.section == section {
                    guard lines.filter({ $0.itemID == candidate.line.itemID }).count < perItem,
                          !lines.contains(candidate.line) else { continue }
                    lines.append(candidate.line)
                    if lines.count == limit { return lines }
                }
            }
            return lines
        }
        let questions = take(.question, limit: 2)
        let alternatives = take(.alternative, limit: 2)
        return TopicBrief(evidence: take(.evidence, limit: 3), alternatives: alternatives, questions: questions)
    }

    private static let ending = try! NSRegularExpression(pattern: #"[。！？!?]+[”’」』"')）]*|\.+[”’"')]*(?=\s|$)"#)
    private static let skip = try! NSRegularExpression(
        pattern: #"(?i)://|file:|www\.|\]\(|(?:[~/\\]|%2f|%5c)[^\s/\\]+(?:[/\\]|%2f|%5c)|[a-f0-9]{32,}|<[^>]+>"#)
    private static let leading = try! NSRegularExpression(pattern: #"^(?:[>#*+•-]+\s+|\d{1,3}[.)、]\s+)+"#)

    private static func sentences(_ body: String) -> [String] {
        var output: [String] = []
        var inFence = false
        let prefix = body.prefix(6_000)
        for raw in prefix.split(whereSeparator: \.isNewline).prefix(100) {
            if output.count >= 36 { break }
            var row = raw.trimmingCharacters(in: .whitespaces)
            if row.hasPrefix("~~~") || row.hasPrefix("```") { inFence.toggle(); continue }
            guard !inFence, !row.isEmpty, !row.hasPrefix("|") else { continue }
            let heading = row.hasPrefix("#")
            let range = NSRange(row.startIndex..., in: row)
            guard skip.firstMatch(in: row, range: range) == nil else { continue }
            row = leading.stringByReplacingMatches(in: row, range: range, withTemplate: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "*_ \t"))
            func append(_ span: Substring) {
                let text = span.trimmingCharacters(in: .whitespaces)
                if !text.isEmpty && text.count <= 160 && (!heading || classify(text.lowercased()) == .question) {
                    output.append(text)
                }
            }
            var start = row.startIndex
            for match in ending.matches(in: row, range: NSRange(row.startIndex..., in: row)) {
                guard let end = Range(match.range, in: row)?.upperBound, output.count < 36 else { break }
                append(row[start..<end])
                start = end
            }
            // Never show an arbitrary prefix as though it were a complete statement.
            if output.count < 36 && (raw.endIndex < prefix.endIndex || prefix.endIndex == body.endIndex) {
                append(row[start...])
            }
        }
        return output
    }

    private static let questionStarts = ["为什么", "怎么办", "怎么", "如何", "怎样", "是否", "能否", "有没有", "哪些", "哪种", "什么时候", "什么是"]
    private static let reservations = [
        "但是", "然而", "不过", "相反", "反而", "另一种观点", "也有人认为", "问题在于", "局限", "有争议", "反例",
        "不代表", "不意味着", "未必", "不一定", "不等于", "不能证明", "无法证明", "仍需验证", "证据不足", "值得商榷",
        "however,", "on the other hand", "does not imply", "counterexample", "not necessarily", "in contrast,"
    ]

    private static func classify(_ text: String) -> Section {
        if text.contains("？") || text.contains("?") || questionStarts.contains(where: text.hasPrefix)
            || text.hasSuffix("吗") || text.hasSuffix("呢") { return .question }
        if text.hasPrefix("但") || text.hasPrefix("but ") || text.contains("，但")
            || reservations.contains(where: { text.contains($0) }) { return .alternative }
        return .evidence
    }

    private static func focusTerms(_ focus: String) -> Set<String> {
        let ignored: Set<String> = ["什么", "如何", "怎么", "怎样", "是否", "我们", "可以", "一个", "真的", "为什"]
        var terms = Set<String>()
        for word in focus.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            if word.count > 2 && word.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                for (a, b) in zip(word, word.dropFirst()) { terms.insert(String([a, b])) }
            } else if word.count >= 2 { terms.insert(String(word)) }
        }
        return terms.subtracting(ignored)
    }
}
