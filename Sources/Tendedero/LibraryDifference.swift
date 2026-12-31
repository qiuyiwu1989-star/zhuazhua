import Foundation

/// Only the IDs the library itself generates may become an outbound key.
/// Legacy local-only references (including paths) remain on this Mac.
extension Merge {
    static func validKey(_ key:String) -> Bool {
        let p = key.components(separatedBy:":")
        func uuid(_ s:String) -> Bool { UUID(uuidString:s)?.uuidString.lowercased() == s }
        func material(_ kind:String,_ id:String) -> Bool {
            switch kind {
            case "picture": return valid(id)
            case "quote", "note": return uuid(id)
            default: return false
            }
        }
        switch p.first {
        case "topic", "quote", "trash": return p.count == 2 && uuid(p[1])
        case "star": return p.count == 3 && material(p[1],p[2])
        case "group": return p.count == 4 && uuid(p[1]) && material(p[2],p[3])
        default: return false
        }
    }

    static func readable(_ key:String, _ row:Revision) -> Bool {
        guard validKey(key), row.rev > 0, row.value.utf8.count <= 1_400_000 else { return false }
        if row.value.isEmpty { return true }
        if key.hasPrefix("topic:") {
            guard let topic = try? decodeSync(ResearchTopic.self,row.value),
                  key == "topic:"+topic.id, !topic.name.isEmpty else { return false }
            return topic.name.trimmingCharacters(in:.whitespacesAndNewlines) == topic.name
        }
        if key.hasPrefix("quote:") {
            guard let q = try? decodeSync(Highlight.self,row.value) else { return false }
            return key == "quote:"+q.id && !q.text.isEmpty
        }
        return row.value == "1"
    }
}

struct LibraryDifference:Codable, Equatable, Identifiable {
    let key:String
    let local:String?
    let base:Revision?
    let cloud:Revision
    var id:String { key }
    var kind:String {
        switch key.components(separatedBy:":").first {
        case "quote": return "划线"
        case "topic": return "研究主题"
        case "trash": return "笔记回收站"
        case "star": return "收藏"
        default: return "主题归属"
        }
    }
    var summary:String {
        let candidates = [local,cloud.value,base?.value].compactMap { $0 }.filter { !$0.isEmpty }
        let text = candidates.first.flatMap { fields($0).dropFirst().first } ?? String(key.suffix(8))
        return kind + " · " + String(text.replacingOccurrences(of:"\n",with:" ").prefix(30))
    }
    var labels:[String] {
        if key.hasPrefix("quote:") { return ["状态","划线","批注","标题","来源","摘录"] }
        if key.hasPrefix("topic:") { return ["状态","主题名称","当前判断","下一步","依据","历史记录"] }
        return ["状态"]
    }
    func fields(_ data:String?) -> [String] {
        let value = data ?? ""
        if key.hasPrefix("quote:") {
            guard let q = try? decodeSync(Highlight.self,value) else { return ["已移除","","","","",""] }
            return ["保留",q.text,q.note,q.title,q.source,q.digest ?? ""]
        }
        if key.hasPrefix("topic:") {
            guard let topic = try? decodeSync(ResearchTopic.self,value) else { return ["已移除","","","","",""] }
            let history = topic.prior.map {
                [$0.updated.formatted(date:.numeric,time:.standard),$0.judgment,$0.next,$0.rationale ?? ""]
                    .filter { !$0.isEmpty }.joined(separator:"\n")
            }.joined(separator:"\n\n")
            return ["保留",topic.name,topic.progress?.judgment ?? "",topic.progress?.next ?? "",
                    topic.progress?.rationale ?? "",history]
        }
        if key.hasPrefix("trash:") { return [value.isEmpty ? "保留笔记" : "移入回收站"] }
        if key.hasPrefix("star:") { return [value.isEmpty ? "未收藏" : "已收藏"] }
        return [value.isEmpty ? "已移出主题" : "在主题内"]
    }
}
