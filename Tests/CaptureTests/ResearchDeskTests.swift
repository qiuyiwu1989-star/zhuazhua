import XCTest
import Foundation
@testable import Tendedero

final class ResearchDeskTests: XCTestCase {
    private let q = LibraryItem.quote(Highlight(text:"保留原文和提问", note:"课堂备用", title:"对话",source:"Codex",createdAt:300))
    private let p = LibraryItem.picture(CaptureRecord(id:"sample",source:"local",file:"local",name:"设计图",created:Date(timeIntervalSince1970:200),ocrText:"如何提问"))
    private let n = LibraryItem.note(TextNote(title:"研讨记录",markdown:"下周讨论",collectedAt:Date(timeIntervalSince1970:100)))

    private func snapshot(scope:String = "all",filter:CaptureScope = .all,query:String = "",active:String? = nil,picks:[String] = []) -> DeskResults {
        let trash = TextNote(title:"丢弃的笔记",deletedAt:Date())
        return DeskResults(items:[n,p,q,.note(trash)],topics:[ResearchTopic(id:"topic",name:"个人记忆")],
                          membership:[q.id:["topic"],p.id:["topic"]],favorites:[p.id],
                          scope:scope,filter:filter,search:query,selection:active,pickedIDs:picks)
    }
    func testHomeOnlyLimitsBrowsing() {
        let images = (1...50).map { index in
            LibraryItem.picture(CaptureRecord(id:"p\(index)",source:"local",file:"local",name:"示例",created:Date(timeIntervalSince1970:Double(index)),ocrText:"研究"))
        }
        let sorted = LibraryItem.results(images,query:"")
        let page = SimplePage(sorted,query:" ",expanded:false)
        XCTAssertEqual(page.rows.map(\.id),["picture:p50","picture:p49","picture:p48","picture:p47"])
        XCTAssertTrue(page.gallery)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.total,50)
        XCTAssertEqual(SimplePage(sorted,query:"",expanded:true).rows.count,50)
        let search = SimplePage(LibraryItem.results(images,query:"研究"),query:"研究",expanded:false)
        XCTAssertEqual(search.rows.count,50)
        XCTAssertFalse(search.gallery)
        XCTAssertFalse(search.hasMore)
    }
    func testSimplePreviewHidesImageTextAndDuplicateHeadings() {
        let page = SimplePage(snapshot().visible,query:"",expanded:false)
        XCTAssertFalse(page.gallery)
        XCTAssertEqual(SimplePage.preview(p,query:""),"图片")
        XCTAssertEqual(SimplePage.preview(p,query:"提问"),"如何提问")
        XCTAssertEqual(SimplePage.preview(q,query:""),"保留原文和提问")
        XCTAssertEqual(SimplePage.preview(n,query:""),"研讨记录")
    }
    func testOnlyRestoreExistingResearchTopics() {
        let topics = [ResearchTopic(id:"topic",name:"记忆")]
        XCTAssertEqual(SimplePage.restored("topic",topics:topics),"topic")
        XCTAssertEqual(SimplePage.restored("inbox",topics:topics),"all")
        XCTAssertEqual(SimplePage.restored("gone",topics:topics),"all")
    }
    func testAnnotationPreviewDoesNotRepeatASearchResult() {
        XCTAssertEqual(SimplePage.annotation(q,query:""),"课堂备用")
        XCTAssertNil(SimplePage.annotation(q,query:"课堂"))
        XCTAssertNil(SimplePage.annotation(p,query:""))
        XCTAssertNil(SimplePage.annotation(n,query:""))
    }
    func testBrowseAndRestore() {
        let page = snapshot(scope:"topic",active:p.id)
        XCTAssertEqual(page.visible.map(\.id),[q.id,p.id])
        XCTAssertEqual(page.active?.id,p.id)
        XCTAssertEqual(page.counts["inbox"],1)
        XCTAssertEqual(page.counts["all"],3)
        XCTAssertEqual(page.counts["topic"],2)
        XCTAssertEqual(snapshot(scope:"inbox").active?.id,n.id)
        XCTAssertEqual(snapshot(scope:"starred").active?.id,p.id)
        XCTAssertEqual(snapshot(scope:"topic",active:"missing").active?.id,q.id)
    }
    func testMixedSearchAndKindFilter() {
        XCTAssertEqual(snapshot(scope:"inbox",query:"记忆 提问").visible.map(\.id),[q.id,p.id])
        XCTAssertEqual(snapshot(filter:.images,query:"提问").active?.id,p.id)
        XCTAssertEqual(snapshot(scope:"topic",filter:.highlights).active?.id,q.id)
        XCTAssertNil(snapshot(scope:"topic",filter:.notes).active)
        XCTAssertEqual(snapshot(query:"课堂").active?.id,q.id)
        XCTAssertEqual(snapshot(filter:.notes).visible.count,1)
    }
    func testSelectionSurvivesSearchAndUnavailableItemsDropOut() {
        let page = snapshot(scope:"inbox",query:"下周",picks:[p.id,"missing",q.id])
        XCTAssertEqual(page.picked.map(\.id),[p.id,q.id])
        XCTAssertEqual(page.visible.count,1)
        XCTAssertEqual(page.active?.id,n.id)
        let text = LibraryItem.citation(page.picked)
        XCTAssertTrue(text.contains("如何提问"))
        XCTAssertTrue(text.contains("保留原文和提问"))
        XCTAssertFalse(text.contains("下周讨论"))
    }
    func testTopicDragPicksWholeSelectionOrJustTheRow() {
        let frames = ["viewport":CGRect(x:0,y:20,width:100,height:150),
                      "topic":CGRect(x:0,y:10,width:100,height:35)]
        let group = LibraryDrag(at:CGPoint(x:25,y:32),row:q.id,selection:[p.id,q.id])
        XCTAssertEqual(group.keys,[p.id,q.id])
        XCTAssertEqual(group.target(in:frames),"topic")
        let single = LibraryDrag(at:CGPoint(x:25,y:16),row:n.id,selection:[p.id,q.id])
        XCTAssertEqual(single.keys,[n.id])
        XCTAssertNil(single.target(in:frames))
        XCTAssertNil(LibraryDrag(at:CGPoint(x:10,y:60),row:p.id,selection:[]).target(in:frames))
    }

    private func home(_ section:String,query:String = "",within:String = "all") -> HomeResults {
        let trash = TextNote(title:"研讨记录",deletedAt:Date(),markdown:"提问")
        return HomeResults(items:[n,p,q,.note(trash)],topics:[ResearchTopic(id:"topic",name:"个人记忆")],
                           membership:[q.id:["topic"],p.id:["topic"]],favorites:[p.id,"absent","note:"+trash.id],
                           section:section,search:query,searchScope:within)
    }
    func testHomeSectionsAreTotalsOfTheActiveLibraryOutsideTheCurrentTopic() {
        XCTAssertEqual(home("topic").rows.map(\.id),[q.id,p.id])
        XCTAssertEqual(home("topic").counts,["all":3,"images":1,"notes":1,"quotes":1,"starred":1])
        XCTAssertEqual(home("starred").rows.map(\.id),[p.id])
        XCTAssertEqual(home("images").rows.map(\.id),[p.id])
        XCTAssertEqual(home("notes").rows.map(\.id),[n.id])
        XCTAssertEqual(home("quotes").rows.map(\.id),[q.id])
        XCTAssertTrue(home("gone").rows.isEmpty)
        XCTAssertEqual(home("all").rows.map(\.id),[q.id,p.id,n.id])
    }

    func testHomeSearchNarrowsMatchesWithoutLosingBrowseScope() {
        let all = home("notes",query:"提问")
        XCTAssertEqual(all.rows.map(\.id),[q.id,p.id])
        XCTAssertEqual(all.counts["all"],2)
        XCTAssertEqual(all.selected,"all")
        XCTAssertEqual(home("notes",query:"提问",within:"starred").rows.map(\.id),[p.id])
        XCTAssertEqual(home("notes",query:"提问",within:"quotes").rows.map(\.id),[q.id])
        let none = home("notes",query:"提问",within:"notes")
        XCTAssertTrue(none.rows.isEmpty)
        XCTAssertEqual(none.counts["all"],2)
        XCTAssertEqual(none.catalog.count,3)
        XCTAssertEqual(home("topic",query:"研讨记录").rows.map(\.id),[n.id])
        XCTAssertEqual(home("topic",query:"  ",within:"notes").rows.map(\.id),[q.id,p.id])
        XCTAssertEqual(home("notes",query:"个人记忆",within:"images").rows.map(\.id),[p.id])
        XCTAssertEqual(home("images",query:"研讨记录",within:"gone").selected,"all")
    }
}
