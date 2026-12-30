import Foundation
@testable import Tendedero
@main struct CheckSync {
    @MainActor static func main() throws {
        let k = "quote:x"
        let a = [k:"original"]
        let base = [k:Revision(rev:1,value:"original")]
        precondition(Merge.changes(a,base:[:],removed:[])[k]?.rev == 0)
        precondition(Merge.changes(a,base:base,removed:[]).isEmpty)
        precondition(Merge.changes([:],base:base,removed:[]).isEmpty)
        precondition(Merge.changes([:],base:base,removed:[k])[k]?.value == "")
        precondition(Merge.changes([k:"new"],base:base,removed:[])[k]?.rev == 1)
        precondition(!Merge.valid("../file"))
        let h = Highlight(text:"采集测试",source:"test")
        let result = try decodeSync(Highlight.self,encodeSync(h))
        precondition(result == h)
        let tmp = URL(fileURLWithPath:FileManager.default.currentDirectoryPath).appendingPathComponent(".build/"+UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:tmp) }
        let a1 = HighlightLibrary(folder:tmp.appendingPathComponent("A"))
        let b1 = HighlightLibrary(folder:tmp.appendingPathComponent("B"))
        try a1.receive(h.id,encodeSync(h))
        try b1.receive(h.id,encodeSync(a1.record(h.id)!))
        precondition(b1.annotate(h.id,note:"第二台电脑"))
        try a1.receive(h.id,encodeSync(b1.record(h.id)!))
        precondition(a1.record(h.id)?.note == "第二台电脑")
        let t = ResearchTopic(id:UUID().uuidString.lowercased(),name:"测试主题")
        let topics = ResearchTopics(directory:tmp)
        try topics.receive("topic:"+t.id,encodeSync(t))
        try topics.receive("group:"+t.id+":quote:"+h.id,"1")
        try topics.receive("star:quote:"+h.id,"1")
        let again = ResearchTopics(directory:tmp)
        precondition(again.memberships["quote:"+h.id] == [t.id] && again.favorites.contains("quote:"+h.id))
        try again.receive("topic:"+t.id,"")
        precondition(again.topics.isEmpty && again.memberships.isEmpty)
        print("PASS Swift sync and isolated two libraries")
    }
}
