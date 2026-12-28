import XCTest
@testable import Tendedero

final class TopicBriefTests: XCTestCase {
    private func context(_ role: String, question: String? = nil) -> QuoteContext {
        QuoteContext(threadID: "thread", messageID: "message", title: "内部标题",
                     role: role, question: question, message: "没有划线的私密上下文。", timestamp: nil)
    }

    func testDistinctEvidenceCounterpointAndActualQuestion() {
        let excerpt = "让孩子解释解题步骤，比记住标准答案更能看出理解程度。"
        let question = "怎么判断孩子真的理解了？"
        let limitation = "不过，只看一次口头解释，容易低估表达能力弱的孩子。"
        let picture = "换一道题，观察学生能否迁移方法。"
        let quote = LibraryItem.quote(Highlight(id: "q", text: excerpt, source: "Codex",
                                                context: context("assistant", question: question)))
        let note = LibraryItem.note(TextNote(id: "n", markdown: "- " + limitation))
        let image = LibraryItem.picture(CaptureRecord(id: "p", source: "local", file: "/private/photo",
                                                      name: "课件", created: Date(), ocrText: picture))
        let brief = TopicBrief.make(items: [image, note, quote], favorites: [quote.id])
        XCTAssertEqual(brief.evidence, [BriefLine(itemID: quote.id, text: excerpt, source: "AI 原话"),
                                        BriefLine(itemID: image.id, text: picture, source: "图片识别文字")])
        XCTAssertEqual(brief.alternatives, [BriefLine(itemID: note.id, text: limitation, source: "图文笔记")])
        XCTAssertEqual(brief.questions, [BriefLine(itemID: quote.id, text: question, source: "当时的问题")])
    }

    func testSpeakerAndAnnotationsStaySeparate() {
        let row = LibraryItem.quote(Highlight(text: "收藏只能说明感兴趣。", note: "收藏不代表认同。", source: "Codex",
                                              context: context("user"), digest: "未验证的摘要。"))
        let brief = TopicBrief.make(items: [row], favorites: [])
        XCTAssertEqual(brief.evidence.first?.source, "我的原话")
        XCTAssertEqual(brief.evidence.map(\.text), ["收藏只能说明感兴趣。"])
        XCTAssertEqual(brief.alternatives.map(\.source), ["我的批注"])
        XCTAssertTrue(brief.questions.isEmpty)
        let summary = LibraryItem.quote(Highlight(text: "建议保存当时的判断。", source: "Codex", kind: "discussion"))
        let plain = LibraryItem.quote(Highlight(text: "回看时把原话和批注分开。", source: "Codex"))
        let image = LibraryItem.picture(CaptureRecord(id: "p", source: "demo", file: "", name: "",
                                                      created: Date(), note: "图片中保留最初的草图。"))
        let sources = TopicBrief.make(items: [summary, plain, image], favorites: []).evidence.map(\.source)
        XCTAssertEqual(Set(sources), ["AI 提炼", "原文摘录", "图片备注"])
    }

    func testNoPromptCommandsMetadataCodeOrAttachmentPaths() {
        let deleted = LibraryItem.note(TextNote(deletedAt: Date(), markdown: "请勿显示已删除内容。"))
        let empty = LibraryItem.quote(Highlight(text: "OK", source: "Codex",
                                               context: context("assistant", question: "请整理成一页。")))
        let attachment = String(repeating: "a", count: 64)
        let body = """
        # 摘录标题
        ![附图](/api/zhuazhua/image/\(attachment))
        [链接](https://example.org/?key=value)
        ~/Documents/私人笔记.md
        %2FUsers%2Fuser%2Fsecret.txt
        \(attachment)
        ~~~swift
        print("代码里的问题？")
        ~~~
        """
        let note = LibraryItem.note(TextNote(markdown: body, sourceURL: "https://example.org"))
        let result = TopicBrief.make(items: [empty, note, deleted], favorites: [deleted.id])
        XCTAssertEqual(result, TopicBrief(evidence: [], alternatives: [], questions: []))
    }

    func testDeDuplicatesAcrossBucketsAndKeepsBestSource() {
        let original = LibraryItem.quote(Highlight(text: "答案还要再验证。先听孩子解释。怎样验证？", source: "课堂"))
        let copy = LibraryItem.note(TextNote(markdown: "答案还要再验证？\n先听孩子解释！\n怎样验证？"))
        let brief = TopicBrief.make(items: [copy, original], favorites: [original.id])
        XCTAssertEqual(brief.evidence.map(\.text), ["答案还要再验证。", "先听孩子解释。"])
        XCTAssertEqual(brief.questions.map(\.text), ["怎样验证？"])
        XCTAssertEqual(brief.questions.first?.itemID, original.id)
        let all = brief.evidence + brief.alternatives + brief.questions
        XCTAssertEqual(Set(all.map(\.id)).count, all.count)
    }

    func testNumericSignsAreNotMarkdownBullets() {
        let item = LibraryItem.note(TextNote(markdown: "-12% 是这组的观察结果。\n+12% 是这组的观察结果。"))
        let decimal = LibraryItem.note(TextNote(markdown: "-1.2% 是这组的观察结果。"))
        let brief = TopicBrief.make(items: [item, decimal], favorites: [])
        XCTAssertEqual(Set(brief.evidence.map(\.text)), ["-12% 是这组的观察结果。", "+12% 是这组的观察结果。", "-1.2% 是这组的观察结果。"])
    }

    func testSortFocusStarsAndBoundedLength() {
        let focus = LibraryItem.note(TextNote(id: "old", markdown: "学生可以用自己的话复述推理。", collectedAt: .distantPast))
        let star = LibraryItem.note(TextNote(id: "star", markdown: "请记住最初的假设。", collectedAt: .distantPast))
        let many = (0..<20).map { i in
            LibraryItem.note(TextNote(id: String(i), markdown: "课堂训练的第\(i)种方案。However, test \(i) has no baseline. Why choose \(i)?",
                                      collectedAt: Date(timeIntervalSince1970: Double(i))))
        }
        let rows = [star, focus] + many
        let brief = TopicBrief.make(items: rows, favorites: [star.id], focus: "如何复述推理")
        XCTAssertEqual(brief.evidence.map(\.itemID), [star.id, focus.id, "note:19"])
        XCTAssertEqual(brief.alternatives.count, 2)
        XCTAssertEqual(brief.questions.count, 2)
        XCTAssertEqual(brief, TopicBrief.make(items: Array(rows.reversed()), favorites: [star.id], focus: "如何复述推理"))
    }

    func testLongRunOnTextIsNeverClippedIntoAClaim() {
        let long = String(repeating: "一些较长的背景文字", count: 850)
        let item = LibraryItem.quote(Highlight(text: "我们先问一个问题。如何看待成本\n" + long, source: "课堂"))
        let brief = TopicBrief.make(items: [item], favorites: [])
        XCTAssertEqual(brief.evidence.map(\.text), ["我们先问一个问题。"])
        XCTAssertEqual(brief.questions.map(\.text), ["如何看待成本"])
        XCTAssertTrue(brief.alternatives.isEmpty)
    }
}
