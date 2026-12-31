import Combine
import Darwin
import Foundation

struct ResearchTopic: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    // Missing in 0.4. Generated excerpts never become the author's judgment.
    var progress: ResearchProgress? = nil
    var history: [ResearchProgress]? = nil
    var prior: [ResearchProgress] { history ?? [] }
}

struct ResearchProgress: Codable, Equatable {
    let judgment: String
    let next: String
    let updated: Date
    var rationale: String? = nil
    var evidenceID: String? = nil

    func matches(_ other: ResearchProgress) -> Bool {
        judgment == other.judgment && next == other.next &&
        rationale == other.rationale && evidenceID == other.evidenceID
    }
}

/// Local organization only. Material keys are opaque references, never file paths to open or remove.
@MainActor
final class ResearchTopics: ObservableObject {
    static let shared = ResearchTopics()
    var markRemoval: ((String) -> Void)?
    @Published private(set) var topics: [ResearchTopic] = []
    @Published private(set) var favorites: Set<String> = []
    @Published private(set) var memberships: [String: Set<String>] = [:]
    @Published var error = ""
    @Published private(set) var lastScope = "all"
    @Published private(set) var lastSelection: String?

    struct State: Codable, Equatable {
        var version = 1
        var topics: [ResearchTopic] = []
        // A display suffix distinguishes homonyms. Never rename another Mac's
        // original or merge evidence just because the titles match.
        var originalNames: [String:String]? = nil
        var favorites: Set<String> = []
        var memberships: [String: Set<String>] = [:]
        var lastScope = "all"
        var lastSelection: String?

        func recognizes(_ scope: String) -> Bool {
            ["all", "starred", "inbox"].contains(scope) || topics.contains { $0.id == scope }
        }

        var valid: Bool {
            let ids = Set(topics.map(\.id))
            let names = Set(topics.map { $0.name.lowercased() })
            return version == 1 && ids.count == topics.count && names.count == topics.count &&
                topics.allSatisfy { UUID(uuidString: $0.id) != nil && !$0.name.isEmpty &&
                    $0.name == $0.name.trimmingCharacters(in: .whitespacesAndNewlines) } &&
                memberships.allSatisfy { !$0.key.isEmpty && !$0.value.isEmpty && $0.value.isSubset(of: ids) } &&
                !favorites.contains("") && recognizes(lastScope) && lastSelection != ""
        }
    }

    private let ledger: URL
    private(set) var state = State()
    private var previousBytes: Data?
    private var readable = true

    init(directory: URL = WebsiteCapture.directory) {
        ledger = directory.appendingPathComponent("research-topics.json")
        do {
            guard let bytes = try read() else { return }
            let loaded = try JSONDecoder().decode(State.self, from: bytes)
            guard loaded.valid else { throw CocoaError(.fileReadCorruptFile) }
            previousBytes = bytes
            publish(loaded)
        } catch {
            readable = false
            self.error = "无法读取本机研究主题，已停止写入并保留原文件"
        }
    }

    func loadRestoredRecords() throws {
        guard readable, topics.isEmpty, favorites.isEmpty, memberships.isEmpty, let data = try read() else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let loaded = try JSONDecoder().decode(State.self,from:data)
        guard loaded.valid else { throw CocoaError(.fileReadCorruptFile) }
        previousBytes = data
        publish(loaded)
    }

    @discardableResult func create(_ name: String, including keys: [String] = []) -> String? {
        guard let name = uniqueName(name) else { return nil }
        guard keys.allSatisfy(Self.validKey) else { error = "资料标识无效"; return nil }
        let topic = ResearchTopic(id: UUID().uuidString.lowercased(), name: name)
        var next = state
        next.topics.append(topic)
        for key in keys { next.memberships[key, default: []].insert(topic.id) }
        return save(next) ? topic.id : nil
    }

    @discardableResult func updateProgress(_ id: String, judgment: String, question: String,
                                           rationale: String = "", evidenceID: String? = nil,
                                           archive: Bool = true) -> Bool {
        guard let i = topics.firstIndex(where: { $0.id == id }) else { return fail("找不到这个主题") }
        let thought = judgment.trimmingCharacters(in: .whitespacesAndNewlines)
        let ask = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard thought.count <= 4000, ask.count <= 1000 else {
            return fail("判断最多 4000 个字，下一步问题最多 1000 个字")
        }
        let why = rationale.trimmingCharacters(in:.whitespacesAndNewlines)
        guard why.count <= 1500 else { return fail("依据最多 1500 个字") }
        if let evidenceID, memberships[evidenceID]?.contains(id) != true {
            return fail("这条资料已移出主题，请重新选择依据")
        }
        let previous = topics[i].progress
        let clearing = thought.isEmpty && ask.isEmpty && why.isEmpty && evidenceID == nil
        let value = ResearchProgress(judgment:thought, next:ask, updated:Date(),
                                     rationale:why.isEmpty ? nil : why, evidenceID:evidenceID)
        if previous?.matches(value) == true || (clearing && previous == nil) {
            error = ""
            return true
        }
        var next = state
        if let previous, archive {
            next.topics[i].history = [previous] + topics[i].prior
        }
        next.topics[i].progress = clearing ? nil : value
        return save(next)
    }

    @discardableResult func restoreProgress(_ id: String, revision: ResearchProgress) -> Bool {
        guard let topic = topics.first(where: { $0.id == id }), topic.prior.contains(revision) else {
            return fail("这条历史记录已不可用")
        }
        let source = revision.evidenceID.flatMap { memberships[$0]?.contains(id) == true ? $0 : nil }
        if source == nil && revision.judgment.isEmpty && revision.next.isEmpty && revision.rationale == nil {
            return fail("这版只关联了一条已移出的资料，当前进展已保留")
        }
        return updateProgress(id,judgment:revision.judgment,question:revision.next,
                              rationale:revision.rationale ?? "",evidenceID:source)
    }

    @discardableResult func clearHistory(_ id: String) -> Bool {
        guard let i = topics.firstIndex(where: { $0.id == id }) else { return fail("找不到这个主题") }
        var next = state
        next.topics[i].history = nil
        return save(next)
    }

    @discardableResult func rename(_ id: String, to name: String) -> Bool {
        guard let i = topics.firstIndex(where: { $0.id == id }) else { return fail("找不到这个主题") }
        guard let name = uniqueName(name, excluding: id) else { return false }
        var next = state
        if next.topics[i].name == name { return true }
        next.topics[i].name = name
        next.originalNames?[id] = nil
        distinguishNames(&next)
        return save(next)
    }

    @discardableResult func delete(_ id: String) -> Bool {
        guard topics.contains(where: { $0.id == id }) else { return fail("找不到这个主题") }
        var next = state
        next.topics.removeAll { $0.id == id }
        next.originalNames?[id] = nil
        distinguishNames(&next)
        for (key, ids) in memberships where ids.contains(id) {
            next.memberships[key] = ids.count == 1 ? nil : ids.subtracting([id])
        }
        if next.lastScope == id {
            next.lastScope = "all"
            next.lastSelection = nil
        }
        guard save(next) else { return false }
        markRemoval?("topic:"+id)
        return true
    }

    @discardableResult func set(_ keys: [String], in topicID: String, included: Bool) -> Bool {
        guard topics.contains(where: { $0.id == topicID }) else { return fail("找不到这个主题") }
        guard keys.allSatisfy(Self.validKey) else { return fail("素材标识无效") }
        var next = state
        for key in Set(keys) {
            if included {
                next.memberships[key, default: []].insert(topicID)
            } else {
                next.memberships[key]?.remove(topicID)
                if next.memberships[key]?.isEmpty == true { next.memberships[key] = nil }
            }
        }
        return save(next)
    }

    /// Undo removes only new links, including when a drag contains previous members.
    func addMissing(_ keys: [String], to id: String) -> [String]? {
        let added = keys.filter { memberships[$0]?.contains(id) != true }
        return set(added,in:id,included:true) ? added : nil
    }

    @discardableResult func toggleFavorite(_ key: String) -> Bool {
        guard Self.validKey(key) else { return fail("素材标识无效") }
        var next = state
        if !next.favorites.insert(key).inserted { next.favorites.remove(key) }
        return save(next)
    }

    func remember(scope: String, selection: String?) {
        var next = state
        next.lastScope = state.recognizes(scope) ? scope : "all"
        next.lastSelection = selection.flatMap { Self.validKey($0) ? $0 : nil }
        guard next.lastScope != lastScope || next.lastSelection != lastSelection else { return }
        _ = save(next)
    }

    private static func validKey(_ key: String) -> Bool {
        !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func uniqueName(_ raw: String, excluding id: String? = nil) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { error = "请输入主题名称"; return nil }
        guard !topics.contains(where: { $0.id != id && $0.name.lowercased() == name.lowercased() }) else {
            error = "这个主题名称已存在"
            return nil
        }
        return name
    }

    private func fail(_ message: String) -> Bool {
        error = message
        return false
    }

    private func publish(_ next: State) {
        state = next
        if topics != next.topics { topics = next.topics }
        if favorites != next.favorites { favorites = next.favorites }
        if memberships != next.memberships { memberships = next.memberships }
        if lastScope != next.lastScope { lastScope = next.lastScope }
        if lastSelection != next.lastSelection { lastSelection = next.lastSelection }
        if !error.isEmpty { error = "" }
    }

    private func read() throws -> Data? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: ledger.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileReadCorruptFile)
            }
        } catch CocoaError.fileReadNoSuchFile { return nil }
        return try Data(contentsOf: ledger)
    }

    private func save(_ next: State) -> Bool {
        guard readable else { return fail("无法读取本机研究主题，已停止写入并保留原文件") }
        guard next != state else { error = ""; return true }
        let fm = FileManager.default
        let directory = ledger.deletingLastPathComponent()
        let tmp = directory.appendingPathComponent(".topics-" + UUID().uuidString)
        do {
            let bytes = try JSONEncoder().encode(next)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { try? fm.removeItem(at: tmp) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: bytes)
            try file.close()
            // Never replace a damaged ledger or changes made by another running copy.
            guard try read() == previousBytes else { return fail("研究主题文件已变动，请重新打开爪爪再试") }
            guard Darwin.rename(tmp.path, ledger.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            previousBytes = bytes
            publish(next)
            return true
        } catch {
            return fail("研究主题保存失败，本机原文件已保留")
        }
    }
}
extension ResearchTopics {
    var syncReadable: Bool { readable }
    var syncTopics:[ResearchTopic] {
        topics.map { topic in
            var value = topic
            value.name = state.originalNames?[topic.id] ?? topic.name
            func syncProgress(_ progress:ResearchProgress) -> ResearchProgress {
                var item = progress
                if let key = item.evidenceID, !Merge.validKey("star:"+key) { item.evidenceID = nil }
                return item
            }
            value.progress = value.progress.map(syncProgress)
            value.history = value.history?.map(syncProgress)
            return value
        }
    }
    private func distinguishNames(_ next:inout State) {
        let originals = next.topics.map { next.originalNames?[$0.id] ?? $0.name }
        let reserved = Set(originals.map { $0.lowercased() })
        var assigned = Set<String>()
        var names:[String:String] = [:]
        let order = next.topics.indices.sorted { next.topics[$0].id < next.topics[$1].id }
        for i in order {
            let raw = originals[i]
            var name = raw
            if assigned.contains(raw.lowercased()) {
                names[next.topics[i].id] = raw
                var n = 2
                repeat {
                    name = raw + "（同名 \(n)）"
                    n += 1
                } while reserved.contains(name.lowercased()) || assigned.contains(name.lowercased())
            }
            next.topics[i].name = name
            assigned.insert(name.lowercased())
        }
        next.originalNames = names.isEmpty ? nil : names
    }
    func receive(_ key:String, _ value:String) throws {
        guard Merge.validKey(key) else { throw CocoaError(.fileReadCorruptFile) }
        var n = state
        let parts = key.components(separatedBy:":")
        let id = parts[1]
        if parts[0] == "topic" {
            if value.isEmpty {
                if topics.contains(where:{$0.id == id}), !delete(id) { throw CocoaError(.fileWriteUnknown) }
                return
            }
            let t = try decodeSync(ResearchTopic.self,value)
            guard t.id == id else { throw CocoaError(.fileReadCorruptFile) }
            n.originalNames?[id] = nil
            if let i = n.topics.firstIndex(where:{$0.id == id}) { n.topics[i] = t }
            else { n.topics.append(t) }
            distinguishNames(&n)
        } else if parts[0] == "star" {
            let k = String(key.dropFirst(5))
            if value.isEmpty { n.favorites.remove(k) } else { n.favorites.insert(k) }
        } else {
            let k = parts.dropFirst(2).joined(separator:":")
            if value.isEmpty {
                n.memberships[k]?.remove(id)
                if n.memberships[k]?.isEmpty == true { n.memberships[k] = nil }
            } else { n.memberships[k,default:[]].insert(id) }
        }
        guard n.valid, save(n) else { throw CocoaError(.fileWriteUnknown) }
    }
}
