import XCTest
@testable import Tendedero

final class ResearchReviewTests: XCTestCase {
    let topic = ResearchTopic(id:"A", name:"主动学习")
    let first = LibraryItem.quote(Highlight(text:"让孩子自己解释为什么这样解。",title:"解题过程",source:"Codex",
            context:QuoteContext(threadID:"t",messageID:"m",title:"测试",role:"assistant",
                                 question:"怎么知道他懂了？",message:"不会带走的上下文",timestamp:nil)))
    let picture = LibraryItem.picture(CaptureRecord(id:"sample", source:"local", file:"/Users/private/location",name:"截图", created:Date(),ocrText:"用熟悉的题目换一个条件再问学生。"))
    let excluded = LibraryItem.note(TextNote(title:"其他主题",markdown:"不要选到这一行。"))
    let deleted = LibraryItem.note(TextNote(title:"不应出现",deletedAt:Date(),markdown:"已经被删除的内容。"))

    func testScopeAndSourceAccounting() {
        let input = ReviewInput(topic:topic,items:[first,picture,excluded,deleted],
                                membership:[first.id:["A","B"],picture.id:["A"],excluded.id:["B"],deleted.id:["A"]],
                                favorites:[excluded.id,picture.id])
        XCTAssertEqual(input.items.map(\.id),[first.id,picture.id])
        XCTAssertEqual(input.favorites,[picture.id])
        XCTAssertTrue(input.breakdown.contains("1 条划线"))
        XCTAssertTrue(input.breakdown.contains("1 张图片"))
        let page = ResearchReview(input)
        XCTAssertEqual(page.sources.count,2)
        for line in page.sections.flatMap(\.lines) {
            XCTAssertEqual(page.sources[page.number(line)-1].id,line.itemID)
            XCTAssertTrue(page.markdown.contains(line.text))
        }
        XCTAssertTrue(page.markdown.contains("AI 原话"))
        XCTAssertTrue(page.markdown.contains("图片识别文字"))
        XCTAssertFalse(page.markdown.contains("我的判断"))
        XCTAssertFalse(page.markdown.contains("不要选到"))
        XCTAssertFalse(page.markdown.contains("已被删除"))
        XCTAssertFalse(page.markdown.contains("/Users/"))
        XCTAssertFalse(page.markdown.contains("不会带走"))
    }

    func testManualJudgmentIsOnlyTakenFromSavedProgress() {
        var active = topic
        let empty = ResearchReview(ReviewInput(topic:active,items:[],membership:[:],favorites:[]))
        XCTAssertFalse(empty.hasContent)
        active.progress = ResearchProgress(judgment:"我的暂定结论",next:"下一次问什么？",updated:Date())
        let page = ResearchReview(ReviewInput(topic:active,items:[],membership:[:],favorites:[]))
        XCTAssertTrue(page.hasContent)
        XCTAssertTrue(page.markdown.contains("我的暂定结论"))
        XCTAssertTrue(page.markdown.contains("下一次问什么？"))
        XCTAssertFalse(page.markdown.contains("资料来源"))
        XCTAssertTrue(page.sources.isEmpty)
    }

    func testRecalculationAfterChanges() {
        let firstPass = ReviewInput(topic:topic,items:[first],membership:[first.id:["A"]],favorites:[])
        let secondPass = ReviewInput(topic:topic,items:[first],membership:[:],favorites:[])
        XCTAssertTrue(firstPass != secondPass)
        XCTAssertTrue(ResearchReview(firstPass).hasContent)
        XCTAssertFalse(ResearchReview(secondPass).hasContent)
    }
}
