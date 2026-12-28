import Foundation
import NaturalLanguage

struct TopicSuggestion: Equatable, Sendable {
    let topic: ResearchTopic
    let terms: [String]
}

/// A read-only match against a snapshot. Call on a background task.
/// Every explanation is either the topic name itself or words shared with the selected material.
enum TopicSuggestions {
    static func best(for item: LibraryItem, topics: [ResearchTopic],
                     membership: [String:Set<String>], catalog: [LibraryItem]) -> TopicSuggestion? {
        let excluded = membership[item.id] ?? []
        let options = topics.filter { !excluded.contains($0.id) }
        guard !Task.isCancelled, !options.isEmpty else { return nil }
        let tokenizer = NLTokenizer(unit: .word)
        let query = Document(fields(item), tokenizer)
        guard !query.words.isEmpty else { return nil }

        var exact: [(topic: ResearchTopic, phrase: String)] = []
        var candidates: [String:Candidate] = [:]
        for topic in options {
            if Task.isCancelled { return nil }
            guard !topic.name.contains(where: { "/\\@".contains($0) }) else { continue }
            let title = Document([topic.name], tokenizer)
            guard !title.words.isEmpty, let phrase = title.phrases.first else { continue }
            if query.phrases.contains(where: { $0.contains(phrase) }) {
                exact.append((topic, phrase))
            }
            let common = title.words.filter(query.vocabulary.contains)
            // A match on one component of a compound name needs corroboration.
            let substantial = common.count >= 2 && common.count * 2 >= title.words.count
            candidates[topic.id] = Candidate(topic: topic, titleWords: common,
                                             titleScore: substantial ? 8 + min(common.count, 5) : 0)
        }
        if !exact.isEmpty {
            // Prefer “AI 教育” to “教育”, but don't break ties by sidebar order.
            guard let match = exact.max(by: { $0.phrase.count < $1.phrase.count }),
                  exact.allSatisfy({ $0.topic.id == match.topic.id ||
                      ($0.phrase != match.phrase && match.phrase.contains($0.phrase)) }) else { return nil }
            return TopicSuggestion(topic: match.topic, terms: [match.topic.name])
        }

        // Bound tokenization and prevent a large topic from crowding out all the others.
        var examined = Set<String>()
        for row in catalog.prefix(4_096) {
            if Task.isCancelled { return nil }
            guard examined.count < 128 else { break }
            guard row.id != item.id, let groups = membership[row.id] else { continue }
            let relevant = groups.filter { (candidates[$0]?.samples ?? 12) < 12 }
            guard !relevant.isEmpty, examined.insert(row.id).inserted else { continue }
            let sample = Document(fields(row), tokenizer)
            guard !sample.words.isEmpty else { continue }
            let common = query.words.filter(sample.vocabulary.contains)
            for id in relevant {
                candidates[id]?.consider(common)
            }
        }

        let ranked = candidates.values.filter { $0.score > 0 }.sorted { $0.score > $1.score }
        guard let winner = ranked.first, !Task.isCancelled else { return nil }
        if ranked.count > 1, winner.score - ranked[1].score < 2 { return nil }
        let reason = winner.titleWords + winner.exampleWords.filter { !winner.titleWords.contains($0) }
        return TopicSuggestion(topic: winner.topic, terms: Array(reason.prefix(3)))
    }

    private struct Candidate {
        let topic: ResearchTopic
        let titleWords: [String]
        let titleScore: Int
        var samples = 0
        var exampleWords: [String] = []

        mutating func consider(_ common: [String]) {
            samples += 1
            // Distinct words must co-occur in one document. Repeated OCR lines count once.
            if common.count >= 2 && common.count > exampleWords.count { exampleWords = common }
        }

        var score: Int {
            if exampleWords.isEmpty { return titleScore }
            let support = 4 + min(5, exampleWords.count) * 2
            return support + (titleScore > 0 ? titleScore : titleWords.isEmpty ? 0 : 2)
        }
    }

    // Deliberately omit paths, private IDs, the rest of a chat transcript and source URLs.
    private static func fields(_ item: LibraryItem) -> [String] {
        switch item {
        case .quote(let q): return [q.title, q.note, q.text]
        case .note(let n): return n.deletedAt == nil ? [n.title, n.tags, n.markdown] : []
        case .picture(let p):
            let label = p.name.contains("/") || p.name.contains("\\") ? "" : p.name
            return [p.tags, p.note, label, p.ocrText ?? ""]
        }
    }

    private struct Document {
        var phrases: [String] = []
        var vocabulary = Set<String>()
        var words: [String] = []

        init(_ fields: [String], _ tokenizer: NLTokenizer) {
            for field in fields where !field.isEmpty {
                let snippet = String(decoding: field.utf8.prefix(6_144), as: UTF8.self)
                    .replacingOccurrences(of: #"(?<![^\s，。；！？、])[^\s，。；！？、]*[/\\@][^\s，。；！？、]*"#,
                                          with: " ", options: .regularExpression)
                    .folding(options: [.widthInsensitive, .diacriticInsensitive, .caseInsensitive],
                             locale: Locale(identifier: "en_US_POSIX"))
                tokenizer.string = snippet
                var tokens: [String] = []
                tokenizer.enumerateTokens(in: snippet.startIndex..<snippet.endIndex) { range, _ in
                    let word = String(snippet[range])
                    tokens.append(word)
                    if Self.meaningful(word), vocabulary.insert(word).inserted { words.append(word) }
                    return tokens.count < 512
                }
                if !tokens.isEmpty { phrases.append(" " + tokens.joined(separator: " ") + " ") }
            }
        }

        private static func meaningful(_ word: String) -> Bool {
            guard (2...24).contains(word.count), !stop.contains(word),
                  word.allSatisfy(\.isLetter) else { return false }
            return word.count >= 3 || !word.allSatisfy(\.isASCII)
        }

        private static let stop: Set<String> = Set("""
        研究 资料 收藏 收集 素材 主题 个人 整理 设计 讨论 提炼 划线 图片 截图 笔记 未命名 文件 新建
        今天 昨天 明天 上午 下午 时间 记录 结果 问题 答案 内容 对话 文字 来源 原文 批注 更新 阅读
        这个 这些 那个 这样 需要 可以 不能 没有 他们 我们 你们 已经 什么 如何 怎么 怎样 为什么 自己
        一个 一些 还是 但是 而是 因为 所以 进行 通过 使用 关于 是否 可能 继续 现在 开始 重要 真的
        codex chatgpt openai screenshot png jpg jpeg pdf markdown note notes image images untitled
        the and for with this that from into how when why what which are was were has have your you our
        about not will can should could would there here more all new use using today yesterday tomorrow
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    }
}
