import XCTest
@testable import Tendedero

@MainActor
final class ResearchTopicTests: XCTestCase {
    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testFirstLaunchStartsEmptyAndDoesNotTouchMaterials() throws {
        let directory = try scratch()
        let source = directory.appendingPathComponent("notes.json")
        let data = Data("original".utf8)
        try data.write(to: source)
        let store = ResearchTopics(directory: directory)
        XCTAssertTrue(store.error.isEmpty)
        XCTAssertTrue(store.topics.isEmpty)
        XCTAssertTrue(store.favorites.isEmpty)
        XCTAssertTrue(store.memberships.isEmpty)
        XCTAssertEqual(store.lastScope, "all")
        XCTAssertNil(store.lastSelection)
        store.remember(scope: "all", selection: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["notes.json"])
        let id = try XCTUnwrap(store.create("  研究笔记\n"))
        XCTAssertEqual(store.topics, [ResearchTopic(id: id, name: "研究笔记")])
        XCTAssertTrue(store.set([source.path], in: id, included: true))
        XCTAssertTrue(store.delete(id))
        XCTAssertEqual(try Data(contentsOf: source), data)
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("research-topics.json").path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
    }

    func testMultipleTopicsBatchRemovalDeletionAndRestoration() throws {
        let directory = try scratch()
        let store = ResearchTopics(directory: directory)
        let first = try XCTUnwrap(store.create("教育"))
        let second = try XCTUnwrap(store.create("产品"))
        XCTAssertTrue(store.set(["note:1", "quote:1", "image:1", "note:1"], in: first, included: true))
        XCTAssertTrue(store.set(["note:1", "quote:1"], in: second, included: true))
        XCTAssertTrue(store.set(["quote:1", "image:1"], in: first, included: false))
        XCTAssertEqual(store.memberships, ["note:1": [first, second], "quote:1": [second]])
        XCTAssertTrue(store.rename(second, to: "设计"))
        XCTAssertTrue(store.toggleFavorite("quote:1"))
        store.remember(scope: second, selection: "quote:1")
        let restored = ResearchTopics(directory: directory)
        XCTAssertEqual(restored.topics, [ResearchTopic(id: first, name: "教育"), ResearchTopic(id: second, name: "设计")])
        XCTAssertEqual(restored.lastScope, second)
        XCTAssertEqual(restored.lastSelection, "quote:1")
        XCTAssertEqual(restored.favorites, ["quote:1"])
        XCTAssertEqual(restored.memberships, store.memberships)
        XCTAssertTrue(restored.delete(second))
        let afterDeletion = ResearchTopics(directory: directory)
        XCTAssertEqual(afterDeletion.lastScope, "all")
        XCTAssertNil(afterDeletion.lastSelection)
        XCTAssertEqual(afterDeletion.favorites, ["quote:1"])
        XCTAssertEqual(afterDeletion.memberships, ["note:1": [first]])
        XCTAssertTrue(afterDeletion.toggleFavorite("quote:1"))
        XCTAssertTrue(ResearchTopics(directory: directory).favorites.isEmpty)
    }

    func testBuiltInScopesAndUnknownScopes() throws {
        let directory = try scratch()
        let store = ResearchTopics(directory: directory)
        for scope in ["inbox", "starred", "all"] {
            store.remember(scope: scope, selection: "image:1")
            let restored = ResearchTopics(directory: directory)
            XCTAssertEqual(restored.lastScope, scope)
            XCTAssertEqual(restored.lastSelection, "image:1")
        }
        store.remember(scope: "missing-topic", selection: nil)
        XCTAssertEqual(ResearchTopics(directory: directory).lastScope, "all")
        XCTAssertNil(ResearchTopics(directory: directory).lastSelection)
    }

    func testInvalidEditsAreRejectedAsAUnit() throws {
        let directory = try scratch()
        let store = ResearchTopics(directory: directory)
        XCTAssertNil(store.create(" \n "))
        let one = try XCTUnwrap(store.create("AI"))
        XCTAssertNil(store.create(" ai "))
        let two = try XCTUnwrap(store.create("设计"))
        XCTAssertFalse(store.rename(two, to: "AI"))
        XCTAssertFalse(store.rename(one, to: " "))
        XCTAssertFalse(store.delete("all"))
        XCTAssertFalse(store.set(["note:1"], in: "inbox", included: true))
        XCTAssertFalse(store.set(["note:1", ""], in: one, included: true))
        XCTAssertFalse(store.toggleFavorite(" "))
        XCTAssertFalse(store.error.isEmpty)
        XCTAssertTrue(store.rename(one, to: "ai"))
        XCTAssertTrue(store.error.isEmpty)
        let restored = ResearchTopics(directory: directory)
        XCTAssertEqual(restored.topics.map(\.name), ["ai", "设计"])
        XCTAssertTrue(restored.memberships.isEmpty)
        XCTAssertTrue(restored.favorites.isEmpty)
    }

    func testDamagedLedgerCannotBeOverwrittenBeforeOrAfterLaunch() throws {
        let directory = try scratch()
        let ledger = directory.appendingPathComponent("research-topics.json")
        let store = ResearchTopics(directory: directory)
        let topic = try XCTUnwrap(store.create("原主题"))
        let damaged = Data("broken".utf8)
        try damaged.write(to: ledger)
        XCTAssertFalse(store.rename(topic, to: "新名称"))
        XCTAssertEqual(store.topics.first?.name, "原主题")
        let reopened = ResearchTopics(directory: directory)
        XCTAssertFalse(reopened.error.isEmpty)
        XCTAssertNil(reopened.create("新主题"))
        XCTAssertFalse(reopened.toggleFavorite("note:1"))
        reopened.remember(scope: "inbox", selection: "note:1")
        XCTAssertEqual(reopened.lastScope, "all")
        XCTAssertEqual(try Data(contentsOf: ledger), damaged)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["research-topics.json"])
    }

    func testSecondCopyCannotReplaceNewerData() throws {
        let directory = try scratch()
        let first = ResearchTopics(directory: directory)
        let second = ResearchTopics(directory: directory)
        let id = try XCTUnwrap(first.create("保留这个主题"))
        XCTAssertNil(second.create("不要覆盖其他进程的修改"))
        XCTAssertTrue(second.topics.isEmpty)
        XCTAssertEqual(ResearchTopics(directory: directory).topics.first?.id, id)
    }

    func testOpenLegacyTopicAndSaveProgressWithoutChangingMaterial() throws {
        let directory = try scratch()
        let ledger = directory.appendingPathComponent("research-topics.json")
        let id = UUID().uuidString.lowercased()
        let legacy = #"{"version":1,"topics":[{"id":"\#(id)","name":"教育"}],"favorites":["quote:a"],"memberships":{"quote:a":["\#(id)"]},"lastScope":"\#(id)","lastSelection":"quote:a"}"#
        try Data(legacy.utf8).write(to: ledger)
        let store = ResearchTopics(directory: directory)
        XCTAssertNil(store.topics.first?.progress)
        XCTAssertTrue(store.updateProgress(id, judgment:" 我的想法\n", question:" 接下来呢？"))
        let updated = ResearchTopics(directory: directory)
        XCTAssertEqual(updated.topics.first?.progress?.judgment,"我的想法")
        XCTAssertEqual(updated.topics.first?.progress?.next,"接下来呢？")
        XCTAssertEqual(updated.favorites,["quote:a"])
        XCTAssertEqual(updated.memberships,["quote:a":[id]])
        XCTAssertEqual(updated.lastSelection,"quote:a")
        XCTAssertEqual(updated.lastScope,id)
        XCTAssertTrue(updated.rename(id, to:"研究"))
        XCTAssertEqual(updated.topics.first?.progress,store.topics.first?.progress)
        XCTAssertFalse(updated.updateProgress("invalid",judgment:"x",question:""))
        XCTAssertFalse(updated.updateProgress(id,judgment:"",question:String(repeating:"问",count:1001)))
        XCTAssertEqual(updated.topics.first?.progress,store.topics.first?.progress)
        XCTAssertTrue(updated.updateProgress(id,judgment:" ",question:""))
        XCTAssertNil(ResearchTopics(directory:directory).topics.first?.progress)
    }

    func testCreateWithMaterialIsAtomicAndDoesNotDropPriorTopics() throws {
        let directory = try scratch()
        let store = ResearchTopics(directory: directory)
        XCTAssertNil(store.create("错误",including:["quote:x",""]))
        XCTAssertTrue(store.topics.isEmpty)
        let a = try XCTUnwrap(store.create("甲",including:["note:a","quote:x","quote:x"]))
        let b = try XCTUnwrap(store.create("乙",including:["quote:x"]))
        XCTAssertEqual(ResearchTopics(directory:directory).memberships,["quote:x":[a,b],"note:a":[a]])
        XCTAssertTrue(store.updateProgress(a, judgment:"a", question:"b"))
        XCTAssertNil(store.topics.last?.progress)
        XCTAssertTrue(store.delete(a))
        XCTAssertEqual(ResearchTopics(directory:directory).memberships,["quote:x":[b]])
    }

    func testUndoSuggestionOnlyRemovesNewLinks() throws {
        let directory = try scratch()
        let store = ResearchTopics(directory:directory)
        let a = try XCTUnwrap(store.create("甲",including:["photo:1"]))
        let b = try XCTUnwrap(store.create("乙",including:["note:2"]))
        let added = try XCTUnwrap(store.addMissing(["photo:1","note:2"],to:a))
        XCTAssertEqual(added,["note:2"])
        XCTAssertEqual(store.addMissing(["note:2"],to:a),[])
        XCTAssertTrue(store.set(added,in:a,included:false))
        XCTAssertEqual(ResearchTopics(directory:directory).memberships,["photo:1":[a],"note:2":[b]])
    }

    func testHistoryRoundTripRestoreAndClear() throws {
        let dir = try scratch()
        let s = ResearchTopics(directory:dir)
        let id = try XCTUnwrap(s.create("变化",including:["quote:1"]))
        XCTAssertTrue(s.updateProgress(id,judgment:"第一版",question:"以前的问题",rationale:"之前的理由",evidenceID:"quote:1"))
        XCTAssertTrue(s.updateProgress(id,judgment:"第二版",question:"新问题",rationale:"新的依据"))
        XCTAssertTrue(s.updateProgress(id,judgment:" 第二版 ",question:"新问题",rationale:"新的依据"))
        let restored = ResearchTopics(directory:dir)
        let topic = try XCTUnwrap(restored.topics.first)
        XCTAssertEqual(topic.prior.count,1)
        let old = try XCTUnwrap(topic.prior.first)
        XCTAssertEqual(old.evidenceID,"quote:1")
        XCTAssertEqual(old.rationale,"之前的理由")
        let review = ResearchReview(ReviewInput(topic:topic,items:[],membership:[:],favorites:[]))
        XCTAssertFalse(review.markdown.contains("之前的理由"))
        XCTAssertFalse(review.markdown.contains("以前的问题"))
        XCTAssertTrue(review.markdown.contains("新的依据"))
        XCTAssertTrue(restored.set(["quote:1"],in:id,included:false))
        XCTAssertTrue(restored.restoreProgress(id,revision:old))
        XCTAssertNil(restored.topics.first?.progress?.evidenceID)
        XCTAssertTrue(restored.memberships.isEmpty)
        XCTAssertEqual(restored.topics.first?.progress?.judgment,"第一版")
        XCTAssertEqual(restored.topics.first?.prior.first?.judgment,"第二版")
        XCTAssertTrue(restored.clearHistory(id))
        let last = ResearchTopics(directory:dir)
        XCTAssertTrue(last.topics[0].prior.isEmpty)
        XCTAssertEqual(last.topics[0].progress?.judgment,"第一版")
        XCTAssertFalse(last.restoreProgress(id,revision:old))
    }

    func testOptOutMissingEvidenceAndClearedProgress() throws {
        let dir = try scratch()
        let s = ResearchTopics(directory:dir)
        let id = try XCTUnwrap(s.create("甲",including:["note:1"]))
        let second = try XCTUnwrap(s.create("乙"))
        XCTAssertFalse(s.updateProgress(second,judgment:"A",question:"",evidenceID:"note:1"))
        XCTAssertTrue(s.updateProgress(id,judgment:"A",question:""))
        XCTAssertTrue(s.updateProgress(id,judgment:"B",question:"",archive:false))
        XCTAssertTrue(s.topics[0].prior.isEmpty)
        XCTAssertTrue(s.updateProgress(id,judgment:"",question:""))
        XCTAssertNil(s.topics[0].progress)
        let old = try XCTUnwrap(s.topics[0].prior.first)
        XCTAssertFalse(s.restoreProgress(second,revision:old))
        XCTAssertTrue(s.restoreProgress(id,revision:old))
        XCTAssertEqual(s.topics[0].progress?.judgment,"B")
        XCTAssertFalse(s.updateProgress(id,judgment:"",question:"",rationale:String(repeating:"x",count:1501)))
        XCTAssertTrue(s.updateProgress(id,judgment:"",question:"",evidenceID:"note:1"))
        XCTAssertTrue(s.updateProgress(id,judgment:"C",question:""))
        let lost = try XCTUnwrap(s.topics[0].prior.first)
        XCTAssertTrue(s.set(["note:1"],in:id,included:false))
        XCTAssertFalse(s.restoreProgress(id,revision:lost))
        XCTAssertEqual(s.topics[0].progress?.judgment,"C")
    }
}
