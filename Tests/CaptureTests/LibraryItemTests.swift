import XCTest
@testable import Tendedero

final class LibraryItemTests: XCTestCase {
    private func sample() -> [Tendedero.LibraryItem] {
        let context = QuoteContext(threadID: "private-thread", messageID: "private-message",
                                   title: "教育", role: "assistant", question: "怎样评价学生？",
                                   message: "不要外带的上下文", timestamp: nil)
        let quote = Highlight(id: "same", text: "先看过程，再看结果。", note: "下次上课试试",
                              source: "Codex", createdAt: 1, context: context)
        let picture = CaptureRecord(id: "same", source: "/Users/private/source.png",
                                    file: "/private/cache/abcdef.png", name: "/tmp/讲义.png",
                                    created: Date(timeIntervalSince1970: 3), note: "课堂练习",
                                    tags: "教育", ocrText: "AI 评价方法")
        let note = TextNote(id: "same", title: "随笔", markdown: "评价方式值得讨论。", tags: "教育",
                            sourceURL: "https://example.com/private-token",
                            collectedAt: Date(timeIntervalSince1970: 2))
        return [.quote(quote), .picture(picture), .note(note)]
    }

    func testCombinedResultsAndMultiwordSearch() {
        let items = sample()
        XCTAssertEqual(LibraryItem.results(items, query: " \n ").map(\.id), ["picture:same", "note:same", "quote:same"])
        XCTAssertEqual(LibraryItem.results(items, query: "教育  评价").map(\.id), ["quote:same", "picture:same", "note:same"])
        XCTAssertEqual(LibraryItem.results(items, query: "coDEx 上课 学生").map(\.id), ["quote:same"])
        XCTAssertEqual(LibraryItem.results(items, query: "ai 课堂 教育").map(\.id), ["picture:same"])
        XCTAssertEqual(LibraryItem.results(items, query: "随笔 教育 讨论").map(\.id), ["note:same"])
        XCTAssertTrue(LibraryItem.results(items, query: "private-token").isEmpty)
        XCTAssertTrue(LibraryItem.results(items, query: "教育 无匹配").isEmpty)
        XCTAssertEqual(items.map(\.kindName), ["划线", "图片", "笔记"])
        XCTAssertEqual(items[1].title, "讲义.png")
    }

    func testTopicScopeAndDeletedNotes() {
        let removed = TextNote(id: "gone", title: "专题", deletedAt: Date(), markdown: "已移除")
        let items = sample() + [.note(removed)]
        let topics = ["note:same": ["专题", "课程"], "note:gone": ["专题", "课程"]]
        XCTAssertEqual(LibraryItem.results(items, query: "专题 课程 讨论", topics: topics).map(\.id), ["note:same"])
        XCTAssertEqual(LibraryItem.results(items, query: "专题", topics: topics).count, 1)
        XCTAssertEqual(LibraryItem.results(items, query: "").count, 3)
        XCTAssertTrue(LibraryItem.citation([.note(removed)]).isEmpty)
    }

    func testNamedTitlesOutrankGeneratedPreviewsAndBodies() {
        let title = TextNote(id: "t", title: "目标", collectedAt: .distantPast)
        let preview = TextNote(id: "p", title: "目标", automaticTitle: true, markdown: "目标在这里",
                               collectedAt: .distantFuture)
        let partial = TextNote(id: "m", title: "我的目标")
        let body = TextNote(id: "b", markdown: "目标")
        let hits = LibraryItem.results([.note(preview), .note(body), .note(partial), .note(title)], query: "目标")
        XCTAssertEqual(hits.map(\.id), ["note:t", "note:m", "note:p", "note:b"])
    }

    func testSnippetsFindTheFieldAndLateHit() {
        let items = sample()
        XCTAssertTrue(items[0].snippet("学生").contains("怎样评价学生"))
        XCTAssertTrue(items[0].snippet("上课").contains("下次上课"))
        XCTAssertTrue(items[1].snippet("ai").contains("AI 评价方法"))
        XCTAssertEqual(items[1].excerpt, "课堂练习")
        let padding = String(repeating: "🌱", count: 1000)
        let sample = LibraryItem.note(TextNote(markdown: padding + "\n目标\n" + padding)).snippet("目标")
        XCTAssertTrue(sample.contains("目标"))
        XCTAssertFalse(sample.contains("\n"))
        XCTAssertLessThanOrEqual(sample.count, 142)
    }

    func testCitationsExposeOnlyRequestedContent() {
        let result = LibraryItem.citation(sample())
        for text in ["怎样评价学生？", "AI 原话", "先看过程，再看结果。", "我的批注", "下次上课试试",
                     "Codex", "收集于", "讲义.png", "课堂练习", "AI 评价方法", "随笔", "评价方式值得讨论。"] {
            XCTAssertTrue(result.contains(text))
        }
        for text in ["/Users/", "/tmp/", "/private/", "private-thread", "private-message",
                     "private-token", "不要外带的上下文", "abcdef.png"] {
            XCTAssertFalse(result.contains(text))
        }
        let digest = String(repeating: "a", count: 64)
        let note = TextNote(markdown: "正文\n![图片](/api/zhuazhua/image/\(digest))")
        XCTAssertFalse(LibraryItem.citation([.note(note)]).contains(digest))
    }

    func testNoFabricatedAttributionOrSubstitutionOfDigest() {
        let summary = LibraryItem.quote(Highlight(text: "一条建议", source: "Codex", kind: "discussion"))
        XCTAssertEqual(summary.kindName, "提炼")
        let text = LibraryItem.citation([summary])
        XCTAssertTrue(text.contains("AI 提炼"))
        XCTAssertFalse(text.contains("原文"))
        let extract = LibraryItem.quote(Highlight(text: "完整选段，重要内容。", source: "剪贴板",
                                                   kind: "extract", digest: "重要内容。"))
        let citation = LibraryItem.citation([extract])
        XCTAssertTrue(citation.contains("完整选段，重要内容。"))
        XCTAssertFalse(citation.contains("AI 原话"))
        XCTAssertFalse(citation.contains("我的原话"))
    }
}
