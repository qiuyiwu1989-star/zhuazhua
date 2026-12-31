import XCTest
@testable import Tendedero

final class TopicSuggestionsTests: XCTestCase {
    private let memory = ResearchTopic(id: "m", name: "个人记忆")
    private let teaching = ResearchTopic(id: "t", name: "AI 教育")

    private func quote(_ text: String, note: String = "") -> Tendedero.LibraryItem {
        .quote(Highlight(text: text, note: note, source: "Codex"))
    }

    private func image(_ text: String, tags: String = "") -> Tendedero.LibraryItem {
        .picture(CaptureRecord(id: "photo", source: "/Users/个人记忆/AI 教育", file: "/tmp/个人记忆.png",
                               name: "/tmp/个人记忆.png", created: Date(), tags: tags, ocrText: text))
    }

    private func best(_ item: Tendedero.LibraryItem, topics: [ResearchTopic]? = nil,
                      samples: [Tendedero.LibraryItem] = [], groups: [String:Set<String>] = [:]) -> TopicSuggestion? {
        TopicSuggestions.best(for: item, topics: topics ?? [memory, teaching], membership: groups,
                              catalog: [item] + samples)
    }

    func testNameCanMatchWithoutAnExample() {
        let row = quote("个人记忆应该保留判断改变的过程。")
        XCTAssertEqual(best(row), TopicSuggestion(topic: memory, terms: ["个人记忆"]))
        XCTAssertEqual(best(quote("一段原话", note: "AI 教育如何培养主动提问？"))?.topic, teaching)
        XCTAssertEqual(best(image("个人记忆系统设计"))?.topic, memory)
        XCTAssertEqual(best(image("", tags: "AI 教育"))?.topic, teaching)
        XCTAssertEqual(best(.note(TextNote(markdown: "## 个人记忆")))?.topic, memory)
        XCTAssertEqual(best(.note(TextNote(tags: "AI 教育")))?.topic, teaching)
    }

    func testEnglishUsesWholeWordsAndCaseFolding() {
        let art = ResearchTopic(id: "art", name: "Art")
        XCTAssertNil(best(quote("Cartography is useful"), topics: [art]))
        XCTAssertEqual(best(quote("Explore ART today."), topics: [art])?.topic, art)
    }

    func testSharedTermsLearnFromAssignedMaterialAcrossTypes() throws {
        let topic = ResearchTopic(id: "label", name: "专题甲")
        let sample = image("课堂 提问 反馈")
        let row = quote("用课堂上的提问激发好奇心。")
        let match = try XCTUnwrap(best(row, topics: [topic], samples: [sample], groups: [sample.id: [topic.id]]))
        XCTAssertEqual(match.topic, topic)
        XCTAssertEqual(match.terms, ["课堂", "提问"])
        XCTAssertNil(best(row, topics: [topic], samples: [sample]))
        XCTAssertNil(best(quote("课堂 课堂 课堂"), topics: [topic], samples: [sample], groups: [sample.id: [topic.id]]))
    }

    func testNoArbitraryTies() {
        let row = quote("个人记忆 和 AI 教育")
        XCTAssertNil(best(row))
        XCTAssertNil(best(row, topics: [teaching, memory]))
        let general = ResearchTopic(id: "g", name: "教育")
        XCTAssertEqual(best(quote("AI 教育"), topics: [general, teaching])?.topic, teaching)
        let sample = quote("课堂 反馈 练习")
        XCTAssertNil(best(image("课堂 反馈"), samples: [sample], groups: [sample.id: [teaching.id, memory.id]]))
    }

    func testAlreadyFiledDeletedAndInactiveMaterialExcluded() {
        let row = quote("个人记忆")
        XCTAssertNil(best(row, groups: [row.id: [memory.id]]))
        XCTAssertNil(best(row, topics: []))
        let deleted = LibraryItem.note(TextNote(title: "个人记忆", deletedAt: Date(), markdown: "课堂 反馈"))
        XCTAssertNil(best(deleted))
        XCTAssertNil(best(image("课堂 反馈"), samples: [deleted], groups: [deleted.id: [memory.id]]))
    }

    func testSkipBoilerplatePathsAndPrivateContext() {
        let names = ["AI", "Codex", "今天", "2026", "截图", "笔记", "图片"]
        let generic = names.map { ResearchTopic(id: $0, name: $0) }
        for topic in generic { XCTAssertNil(best(quote(topic.name), topics: [topic])) }
        XCTAssertNil(best(image("")))
        XCTAssertNil(best(quote("/Users/个人记忆/file.png https://example.com/个人记忆")))
        XCTAssertNil(best(.note(TextNote(markdown: "![图](/tmp/个人记忆/图.png)", sourceURL: "https://example.com/个人记忆"))))
        let context = QuoteContext(threadID: "1", messageID: "2", title: "个人记忆", role: "user",
                                   question: "个人记忆", message: "个人记忆", timestamp: nil)
        XCTAssertNil(best(.quote(Highlight(text: "别的材料", source: "个人记忆", context: context))))
    }
}
