import Foundation

/// A read-only view of the three local collections. IDs stay stable across edits.
enum LibraryItem: Identifiable, Equatable {
    case quote(Highlight), picture(CaptureRecord), note(TextNote)

    var id: String {
        switch self {
        case .quote(let x): "quote:" + x.id
        case .picture(let x): "picture:" + x.id
        case .note(let x): "note:" + x.id
        }
    }
    var date: Date {
        switch self {
        case .quote(let x): x.date
        case .picture(let x): x.created
        case .note(let x): x.collectedAt
        }
    }
    var kindName: String {
        switch self {
        case .quote(let x): x.kind == "discussion" || x.kind == "extract" ? "提炼" : "划线"
        case .picture: "图片"
        case .note: "笔记"
        }
    }
    var sourceLabel: String {
        switch self {
        case .quote(let x): [x.source, x.byline].filter { !$0.isEmpty }.joined(separator: " · ")
        case .picture(let x): (x.shotOrigin?.label ?? "本机图片") + ((x.ocrText ?? "").isEmpty ? "" : " · OCR")
        case .note: "图文笔记"
        }
    }
    private var namedTitle: String {
        switch self {
        case .quote(let x): return x.title.isEmpty ? (x.context?.title ?? "") : x.title
        case .note(let x): return x.title
        case .picture(let x):
            // The source and stored file are full paths. Never export either path.
            let name = x.name.isEmpty ? x.source : x.name
            return name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        }
    }
    var title: String {
        let name = namedTitle
        if !name.isEmpty { return name }
        switch self {
        case .quote(let x): return x.heading
        case .picture: return "未命名图片"
        case .note: return "未命名笔记"
        }
    }
    private var deleted: Bool {
        if case .note(let x) = self { return x.deletedAt != nil }
        return false
    }
    // Search the user's material, not internal file locations or private identifiers.
    private var fields: [String] {
        switch self {
        case .quote(let x): [x.digest ?? "", x.text, x.note, x.context?.question ?? "", x.context?.title ?? ""]
        case .picture(let x): [x.note, x.ocrText ?? "", x.tags, x.shotOrigin?.label ?? ""]
        case .note(let x): [x.markdown, x.tags]
        }
    }
    private static func terms(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    static func results(_ items: [LibraryItem], query: String, topics: [String: [String]] = [:]) -> [LibraryItem] {
        let words = terms(query)
        let live = items.filter { !$0.deleted }
        guard !words.isEmpty else { return live.sorted { $0.date > $1.date } }
        let phrase = words.joined(separator: " ")
        let hits = live.compactMap { item -> (item: LibraryItem, rank: Int)? in
            let name = item.namedTitle
            let rest = item.fields + [item.sourceLabel, item.kindName] + (topics[item.id] ?? [])
            var rank = 0
            for word in words {
                if name.localizedCaseInsensitiveContains(word) { rank += 1 }
                else if !rest.contains(where: { $0.localizedCaseInsensitiveContains(word) }) { return nil }
            }
            // A suggested preview of the first line is a content hit, not a named title.
            if case .note(let note) = item, note.automaticTitle == true { rank = 0 }
            else if name.localizedCaseInsensitiveCompare(phrase) == .orderedSame { rank += 1 }
            return (item, rank)
        }
        return hits.sorted { a, b in
            a.rank == b.rank ? a.item.date > b.item.date : a.rank > b.rank
        }.map(\.item)
    }

    var excerpt: String { snippet("") }

    func snippet(_ query: String) -> String {
        let words = Self.terms(query)
        let content = fields
        func window(_ text: String, near match: String.Index) -> String {
            let start = text.index(match, offsetBy: -32, limitedBy: text.startIndex) ?? text.startIndex
            let slice = text[start...].prefix(140)
            let sample = slice.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return (start == text.startIndex ? "" : "…") + sample + (slice.endIndex == text.endIndex ? "" : "…")
        }
        if !words.isEmpty {
            for field in content {
                for word in words {
                    if let hit = field.range(of: word, options: .caseInsensitive, locale: .current) {
                        return window(field, near: hit.lowerBound)
                    }
                }
            }
        }
        for field in content where !field.isEmpty {
            let preview = window(field, near: field.startIndex)
            if !preview.isEmpty { return preview }
        }
        return ""
    }

    /// Plain Markdown for a user-initiated copy. Include selected content only,
    /// not the surrounding transcript, source URLs, attachment hashes or IDs.
    static func citation(_ items: [LibraryItem]) -> String {
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd HH:mm"
        return items.filter { !$0.deleted }.map { item in
            let label = item.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            var blocks = ["## " + label, "\(item.sourceLabel) · 收集于 \(clock.string(from: item.date))"]
            func append(_ label: String, _ body: String?) {
                guard let body, !body.isEmpty else { return }
                blocks.append("**\(label)**\n\n> " + body.replacingOccurrences(of: "\n", with: "\n> "))
            }
            switch item {
            case .quote(let x):
                append("当时的问题", x.context?.question)
                append(x.kind == "discussion" ? "AI 提炼" : "原文", x.text)
                append("我的批注", x.note)
            case .picture(let x):
                append("图片备注", x.note)
                append("图片识别文字（OCR）", x.ocrText)
            case .note(let x):
                let text = x.markdown.replacingOccurrences(
                    of: #"!\[[^\]\n]*\]\(/api/zhuazhua/image/[a-fA-F0-9]{64}\)"#,
                    with: "〔笔记附图〕", options: .regularExpression)
                append("笔记正文", text)
            }
            return blocks.joined(separator: "\n\n")
        }.joined(separator: "\n\n---\n\n")
    }
}
