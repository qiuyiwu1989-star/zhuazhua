import Foundation

/// Immutable input shared by the preview and the reader. Search results never
/// widen the set of material that can be included in a topic review.
struct ReviewInput: Equatable {
    let topic: ResearchTopic
    let items: [LibraryItem]
    let favorites: Set<String>

    init(topic: ResearchTopic, items: [LibraryItem], membership: [String:Set<String>], favorites: Set<String>) {
        self.topic = topic
        self.items = items.filter { item in
            if case .note(let note) = item, note.deletedAt != nil { return false }
            return membership[item.id]?.contains(topic.id) == true
        }
        self.favorites = favorites.intersection(self.items.map(\.id))
    }

    var breakdown: String {
        let counts = Dictionary(grouping: items, by: \.kindName).mapValues(\.count)
        let units = [("划线","条划线"),("提炼","条提炼"),("图片","张图片"),("笔记","篇笔记")]
        let parts = units.compactMap { kind, label in counts[kind].map { "\($0) \(label)" } }
        return parts.isEmpty ? "还没有资料" : parts.joined(separator: "  ·  ")
    }
}

struct ResearchReview {
    struct Section: Identifiable {
        let title: String
        let lines: [BriefLine]
        var id: String { title }
    }
    let input: ReviewInput
    let sections: [Section]
    let sources: [LibraryItem]

    init(_ input: ReviewInput) {
        self.input = input
        let brief = TopicBrief.make(items:input.items, favorites:input.favorites,
                                    focus:input.topic.progress?.next ?? "")
        let indexed = Dictionary(input.items.map { ($0.id, $0) }, uniquingKeysWith:{ a,_ in a })
        var included = Set<String>()
        var sources = [LibraryItem]()
        var sections = [Section]()
        for (heading, lines) in [("关键摘录",brief.evidence),("其他视角",brief.alternatives),("资料中的问题",brief.questions)] {
            let available = lines.filter { indexed[$0.itemID] != nil }
            guard !available.isEmpty else { continue }
            for line in available where included.insert(line.itemID).inserted {
                if let item = indexed[line.itemID] { sources.append(item) }
            }
            sections.append(Section(title:heading,lines:available))
        }
        self.sections = sections
        self.sources = sources
    }

    var hasContent: Bool { input.topic.progress != nil || !sections.isEmpty }
    func number(_ line: BriefLine) -> Int { (sources.firstIndex { $0.id == line.itemID } ?? 0) + 1 }

    /// Only what appeared in this overview. Never substitute the full OCR,
    /// hidden conversation, local paths or a generated opinion for an excerpt.
    var markdown: String {
        var blocks = ["# " + input.topic.name]
        if let progress = input.topic.progress {
            if !progress.judgment.isEmpty { blocks.append("## 我的判断\n\n" + progress.judgment) }
            if let reason = progress.rationale { blocks.append("## 判断依据\n\n" + reason) }
            if let id = progress.evidenceID, let item = input.items.first(where:{ $0.id == id }) {
                blocks.append("关联资料 · " + item.title.split(whereSeparator:\.isWhitespace).joined(separator:" "))
            }
            if !progress.next.isEmpty { blocks.append("## 下一步想弄清的问题\n\n" + progress.next) }
        }
        for section in sections {
            let lines = section.lines.map { line in
                "> " + line.text.replacingOccurrences(of:"\n",with:"\n> ") + "\n\n[\(number(line))] " + line.source
            }
            blocks.append("## " + section.title + "\n\n" + lines.joined(separator:"\n\n"))
        }
        if !sources.isEmpty {
            let clock = DateFormatter()
            clock.locale = Locale(identifier:"en_US_POSIX")
            clock.dateFormat = "yyyy-MM-dd HH:mm"
            let list = sources.enumerated().map { i, item in
                let title = item.title.split(whereSeparator:\.isWhitespace).joined(separator:" ")
                return "[\(i+1)] \(title) · \(item.kindName) · \(clock.string(from:item.date))"
            }
            blocks.append("## 资料来源\n\n" + list.joined(separator:"\n"))
        }
        return blocks.joined(separator:"\n\n")
    }
}

struct SuggestionInput: Equatable {
    let item: LibraryItem
    let topics: [ResearchTopic]
    let membership: [String:Set<String>]
    let catalog: [LibraryItem]

    func best() async -> TopicSuggestion? {
        guard !topics.isEmpty, !Task.isCancelled else { return nil }
        let job = Task.detached(priority:.utility) {
            TopicSuggestions.best(for:item, topics:topics, membership:membership, catalog:catalog)
        }
        return await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
    }
}
