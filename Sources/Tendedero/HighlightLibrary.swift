import Foundation
import AppKit
import NaturalLanguage

// The MCP process owns no database connection. A completed file is one durable entry.
// Author and question are evidence only when a single archived message matches.
struct Highlight: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString.lowercased()
    var text: String
    var note = ""
    var title = ""
    var source: String
    var kind = "quote"
    var createdAt = Date().timeIntervalSince1970
    var threadID: String?
    var fromMCP = false
    var context: QuoteContext?
    var matchState: String?
    var digest: String?

    var isCodex: Bool {
        fromMCP || ["codex", "chatgpt", "com.openai.codex"].contains(source.lowercased())
    }
    var canMatch: Bool { kind != "discussion" && (isCodex || source.contains("剪贴板")) }
    var date: Date { Date(timeIntervalSince1970: createdAt) }
    var heading: String {
        if !title.isEmpty { return title }
        if let name = context?.title, !name.isEmpty { return name }
        return kind == "discussion" ? "讨论提炼" : kind == "extract" ? "讨论摘句" : "原文划线"
    }
    var byline: String {
        if kind == "discussion" { return "AI 提炼" }
        if let role = context?.role {
            if role == "user" { return "我的原话" }
            if role == "assistant" || role == "ai" { return "AI 原话" }
        }
        return "摘录"
    }
    var status: String {
        if context != nil { return "已关联原文" }
        switch matchState {
        case "ambiguous": return "无法唯一定位"
        case "missing": return "暂未匹配原文"
        case "unavailable": return "暂无本机对话归档"
        default: return canMatch ? "待匹配" : "已收藏"
        }
    }
    func matches(_ keyword: String) -> Bool {
        let fields = [text, title, note, source, heading, byline, context?.question ?? "", digest ?? ""]
        return keyword.split(whereSeparator: \.isWhitespace).allSatisfy { word in
            fields.contains { $0.localizedCaseInsensitiveContains(String(word)) }
        }
    }
}

enum QuoteDigest {
    // Extract sentences verbatim. No network, no AI attribution or generated claims.
    static func extract(_ input: String) -> String {
        let tokenizer = NLTokenizer(unit: .sentence)
        let text = String(input.prefix(40_000))
        var seen = Set<String>()
        var candidates: [(Int, Int, String)] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let body = String(line).trimmingCharacters(in: .whitespaces)
            tokenizer.string = body
            tokenizer.enumerateTokens(in: body.startIndex..<body.endIndex) { range, _ in
                let s = body[range].trimmingCharacters(in: .whitespaces)
                if s.count >= 6 && s.count < 500 && seen.insert(s).inserted {
                    let cues = ["关键","决定","核心","结论","因此","建议","优先","需要","先做","原因","问题","下一步","应该","必须","重要","可以","decide","recommend","next step","because"]
                    let weight = cues.filter { s.localizedCaseInsensitiveContains($0) }.count * 3
                        + (12...130 ~= s.count ? 2 : 0) + (candidates.isEmpty ? 1 : 0)
                    candidates.append((candidates.count, weight, s))
                }
                return candidates.count < 300
            }
            if candidates.count >= 300 { break }
        }
        return candidates.sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
            .prefix(3).sorted { $0.0 < $1.0 }.map { $0.2 }.joined(separator: "\n\n")
    }
}

struct HighlightDisk {
    let folder: URL
    private let fm = FileManager.default
    func url(_ id: String) throws -> URL {
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id else { throw CocoaError(.fileWriteInvalidFileName) }
        return folder.appendingPathComponent(id + ".json")
    }
    func prepare() throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }
    func read(_ file: URL) throws -> Highlight {
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= 4_194_304 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let record = try JSONDecoder().decode(Highlight.self, from: Data(contentsOf: file))
        guard try url(record.id).lastPathComponent == file.lastPathComponent, !record.text.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return record
    }
    func load() throws -> ([Highlight], Int) {
        try prepare()
        let urls = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey], options: [.skipsHiddenFiles])
            .filter { $0.pathExtension == "json" }
        let entries = urls.compactMap { try? read($0) }.sorted { $0.createdAt > $1.createdAt }
        return (entries, urls.count - entries.count)
    }
    func write(_ item: Highlight, new: Bool) throws {
        try prepare()
        let target = try url(item.id)
        if !new { _ = try read(target) }
        let data = try JSONEncoder().encode(item)
        guard data.count <= 4_194_304 else { throw CocoaError(.fileWriteOutOfSpace) }
        let tmp = folder.appendingPathComponent("." + UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        try data.write(to: tmp, options: .withoutOverwriting)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        if new { try fm.moveItem(at: tmp, to: target) }
        else if rename(tmp.path, target.path) != 0 { throw CocoaError(.fileWriteUnknown) }
    }
}

@MainActor final class HighlightLibrary: ObservableObject {
    static let shared = HighlightLibrary()
    var markRemoval: ((String) -> Void)?
    @Published private(set) var items = [Highlight]()
    @Published private(set) var matching = Set<String>()
    @Published var error = ""
    private let disk: HighlightDisk
    private let archiveHome: URL
    private let queue = DispatchQueue(label: "com.qiuyiwu.capture.context", qos: .utility)
    private var monitor: DispatchSourceFileSystemObject?
    private var attempts = Set<String>()
    private var pendingReload: DispatchWorkItem?

    init(folder: URL = WebsiteCapture.directory.appendingPathComponent("Highlights"), home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        disk = HighlightDisk(folder: folder)
        archiveHome = home
    }
    func loadRestoredRecords() throws {
        let resume = monitor != nil
        pendingReload?.cancel()
        monitor?.cancel()
        monitor = nil
        if resume { start() } else { reload(resolve:false) }
        guard error.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
    }
    func start() {
        reload()
        guard monitor == nil else { return }
        let fd = open(disk.folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename], queue: .main)
        watcher.setCancelHandler { close(fd) }
        watcher.setEventHandler { [weak self] in
            guard let self else { return }
            self.pendingReload?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.reload() }
            self.pendingReload = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
        monitor = watcher
        watcher.resume()
    }
    func reload(resolve: Bool = true) {
        do {
            let (rows, bad) = try disk.load()
            if rows != items { items = rows }
            error = bad == 0 ? "" : "\(bad) 条划线无法读取，已保留原件"
            if resolve {
                for row in rows.prefix(24) where row.canMatch && row.context == nil && row.matchState == nil && !attempts.contains(row.id) {
                    match(row.id)
                }
            }
        } catch { self.error = "无法读取本机划线，请检查目录权限" }
    }
    func record(_ id: String) -> Highlight? { items.first { $0.id == id } }
    @discardableResult func add(_ text: String, source: String, extract: Bool = false, resolve: Bool = true) throws -> (Highlight, Bool) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 524_288 else { throw CaptureFailure(message: "请选择 512 KB 以内的文字") }
        let kind = extract ? "extract" : "quote"
        if let found = items.first(where: { $0.text == text && $0.source == source && $0.kind == kind && abs($0.date.timeIntervalSinceNow) < 60 && FileManager.default.fileExists(atPath: disk.folder.appendingPathComponent($0.id + ".json").path) }) {
            return (found, false)
        }
        var entry = Highlight(text: text, source: source, kind: kind)
        if extract {
            let digest = QuoteDigest.extract(text)
            entry.digest = digest.isEmpty ? nil : digest
        }
        try disk.write(entry, new: true)
        items.insert(entry, at: 0)
        if resolve { match(entry.id) }
        return (entry, true)
    }
    @discardableResult func annotate(_ id: String, note: String) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return false }
        var item = items[i]
        item.note = note
        return update(item)
    }
    private func update(_ item: Highlight) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return false }
        do {
            try disk.write(item, new: false)
            items[i] = item
            return true
        } catch { self.error = "写入失败，请检查本机文件"; return false }
    }
    @discardableResult func remove(_ id: String) -> Bool {
        guard record(id) != nil else { return false }
        do {
            let file = try disk.url(id)
            _ = try disk.read(file)
            try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            items.removeAll { $0.id == id }
            markRemoval?("quote:"+id)
            return true
        } catch { self.error = "无法移到废纸篓"; return false }
    }
    func match(_ id: String, retry: Bool = true) {
        guard let value = record(id), value.canMatch, value.context == nil, !matching.contains(id) else { return }
        matching.insert(id)
        attempts.insert(id)
        let home = archiveHome
        queue.async { [weak self] in
            let result = QuoteArchive.match(value.text, threadID: value.threadID, home: home)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.matching.remove(id)
                guard var fresh = self.record(id) else { return }
                switch result {
                case .found(let context):
                    fresh.context = context
                    fresh.threadID = context.threadID
                    fresh.matchState = "found"
                case .ambiguous: fresh.matchState = "ambiguous"
                case .unavailable: fresh.matchState = "unavailable"
                case .missing:
                    fresh.matchState = "missing"
                    if retry && abs(value.date.timeIntervalSinceNow) < 300 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 35) { [weak self] in self?.match(id, retry: false) }
                    }
                }
                _ = self.update(fresh)
            }
        }
    }
}
extension HighlightLibrary {
    func receive(_ id:String,_ value:String) throws {
        let current = record(id)
        if value.isEmpty {
            if current != nil && !remove(id) { throw CocoaError(.fileWriteUnknown) }
            return
        }
        var q = try decodeSync(Highlight.self,value)
        guard q.id == id, !q.text.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        q.context = current?.context
        q.matchState = current?.matchState
        try disk.write(q,new: current == nil)
        reload(resolve:false)
    }
}
