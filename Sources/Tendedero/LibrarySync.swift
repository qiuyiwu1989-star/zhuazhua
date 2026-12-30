import Foundation
import CryptoKit

struct Revision: Codable, Equatable {
    var rev: Int
    var value: String
}
func encodeSync<T: Encodable>(_ obj:T) throws -> String {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
    return try e.encode(obj).base64EncodedString()
}
func decodeSync<T: Decodable>(_ t:T.Type,_ s:String) throws -> T {
    guard let raw = Data(base64Encoded:s) else { throw CocoaError(.fileReadCorruptFile) }
    return try JSONDecoder().decode(t,from:raw)
}
struct RemoteLibrary: Decodable {
    struct Picture: Decodable {
        let digest, name, note, tags, ocr, collectedAt, modifiedAt, mime: String
    }
    struct Memo: Decodable {
        let id, title, markdown, tags, sourceURL, collectedAt, modifiedAt:String
        let version:Int
        let attachments:[String]
    }
    let rows:[String:Revision]
    let pictures:[Picture]
    let notes:[Memo]
}
enum Merge {
    static func changes(_ local:[String:String],base:[String:Revision],removed:Set<String>) -> [String:Revision] {
        var out = [String:Revision]()
        for (k,s) in local where base[k]?.value != s {
            out[k] = Revision(rev:base[k]?.rev ?? 0,value:s)
        }
        for k in removed where local[k] == nil && base[k]?.value != "" {
            out[k] = Revision(rev:base[k]?.rev ?? 0,value:"")
        }
        return out
    }
    static func valid(_ id:String)->Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
@MainActor final class LibrarySync {
    static let shared = LibrarySync()
    private let vault = VaultSync.shared
    private let fm = FileManager.default
    private let dir = WebsiteCapture.directory
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        return URLSession(configuration:configuration,delegate:CaptureRedirects(),delegateQueue:nil)
    }()
    private var busy = false
    private var baseURL:URL { dir.appendingPathComponent("sync-base.json") }
    private var removed:Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey:"libraryRemovals") ?? []) }
        set { UserDefaults.standard.set(Array(newValue),forKey:"libraryRemovals") }
    }
    func mark(_ key:String) { removed.insert(key) }
    func start() {
        Task {
            while true {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                await run()
            }
        }
    }
    func snapshot() throws -> [String:String] {
        let topics = ResearchTopics.shared
        let quotes = HighlightLibrary.shared
        guard topics.syncReadable, quotes.error.isEmpty else { throw CaptureFailure(message:"本机主题或划线读取异常，已暂停同步") }
        var out = [String:String]()
        for var q in quotes.items {
            q.matchState = nil
            q.context = nil
            out["quote:"+q.id] = try encodeSync(q)
        }
        for t in topics.topics { out["topic:"+t.id] = try encodeSync(t) }
        for k in topics.favorites { out["star:"+k] = "1" }
        for (k,ids) in topics.memberships { for id in ids { out["group:"+id+":"+k] = "1" } }
        for n in Notes.shared.records where n.deletedAt != nil { out["trash:"+n.id] = "1" }
        return out
    }
    private func fetch(_ path:String, body:Data? = nil) async throws -> Data {
        guard vault.automatic, vault.sessionConnected else { throw CancellationError() }
        var req = try await vault.authorizedRequest(URL(string:"https://qiuyiwu.com/api/zhuazhua/"+path)!)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        let (bytes,response) = try await session.data(for:req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            if [301,302,303,307,308,401,403].contains(status) { vault.sessionConnected = false }
            throw CaptureFailure(message:"资料库请求失败 HTTP \(status)，请检查网站登录和网络")
        }
        guard vault.automatic else { throw CancellationError() }
        return bytes
    }
    func run() async {
        guard !busy, vault.automatic else { return }
        busy = true
        defer { busy = false }
        if !vault.sessionConnected && !(vault.connecting) { _ = await vault.connectWebsite() }
        guard vault.sessionConnected else { vault.libraryStatus = "登录网站后恢复跨设备同步"; return }
        do {
            var base = [String:Revision]()
            if fm.fileExists(atPath:baseURL.path) {
                base = try JSONDecoder().decode([String:Revision].self,from:Data(contentsOf:baseURL))
            }
            let local = try snapshot()
            var deleted = removed
            for k in base.keys where k.hasPrefix("star:") || k.hasPrefix("group:") { deleted.insert(k) }
            let delta = Merge.changes(local,base:base,removed:deleted)
            var send = [String:Revision](), size = 0
            for (k,v) in delta.sorted(by:{$0.key < $1.key}) {
                size += k.utf8.count + v.value.utf8.count + 64
                if v.value.utf8.count > 1400000 { throw CaptureFailure(message:"单条资料超过同步限制，已保留本机") }
                if size > 2800000 { break }
                send[k] = v
            }
            let bytes = try await fetch("library",body:send.isEmpty ? nil : try JSONEncoder().encode(send))
            let cloud = try JSONDecoder().decode(RemoteLibrary.self,from:bytes)
            let latest = try snapshot()
            var conflicts = 0
            let before = base
            for k in cloud.rows.keys.sorted(by:{($0.hasPrefix("topic:") ? 0:1,$0) < ($1.hasPrefix("topic:") ? 0:1,$1)}) {
                guard let row = cloud.rows[k], let id = k.split(separator:":").dropFirst().first else { continue }
                // An edit during upload must retain the acknowledged base for its next revision.
                if latest[k] != local[k] {
                    if send[k]?.value == row.value { base[k] = row }
                    continue
                }
                if row.value == (latest[k] ?? "") {
                    base[k] = row
                    if removed.contains(k) { removed.remove(k) }
                    continue
                }
                if removed.contains(k) && delta[k] == nil { continue }
                if delta[k] != nil {
                    if row.rev != base[k]?.rev { conflicts += 1 }
                    continue
                }
                if k.hasPrefix("quote:") { try HighlightLibrary.shared.receive(String(id),row.value) }
                else if k.hasPrefix("trash:") {
                    guard !Notes.shared.busy, Notes.shared.records.contains(where:{$0.id == id}) else { continue }
                    Notes.shared.setTrashed(String(id),trashed:!row.value.isEmpty)
                    guard Notes.shared.records.contains(where:{$0.id == id && ($0.deletedAt != nil) == !row.value.isEmpty}) else { continue }
                } else { try ResearchTopics.shared.receive(k,row.value) }
                if removed.contains(k) { removed.remove(k) }
                base[k] = row
            }
            if before != base { try JSONEncoder().encode(base).write(to:baseURL,options:.atomic) }
            conflicts += try mergeNotes(cloud)
            let notes = Notes.shared
            if !notes.busy {
                let dirty = notes.records.filter { $0.deletedAt == nil && $0.syncedAt == nil && !$0.markdown.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && Date().timeIntervalSince($0.modifiedAt)>3 }
                if !dirty.isEmpty { notes.enqueue(dirty.map(\.id)) }
            }
            var failures = 0
            let images = WebsiteCapture.shared
            let retry = images.records.filter { $0.readyForSync && !images.recognizing.contains($0.id) }
            if !retry.isEmpty && !vault.busy { vault.enqueue(retry.map(\.id),model:images,automaticRequest:true) }
            for (i,p) in cloud.pictures.enumerated() {
                guard vault.automatic else { return }
                do { conflicts += try await picture(p,i,cloud.pictures.count) }
                catch is CancellationError { return }
                catch { failures += 1 }
            }
            let missing = images.records.filter { !fm.fileExists(atPath:$0.file) }.count
            let pending = images.records.filter { $0.readyForSync }.count + notes.records.filter { $0.deletedAt == nil && $0.syncedAt == nil && !$0.markdown.isEmpty }.count + delta.count - send.count
            vault.libraryStatus = "云端图片 \(cloud.pictures.count) · 笔记 \(cloud.notes.count) · 划线 \(cloud.rows.filter{$0.key.hasPrefix("quote:") && !$0.value.value.isEmpty}.count) · \(Date().formatted(date:.omitted,time:.standard))" +
                (missing > 0 ? " · 原图缺失 \(missing)" : "") + (pending > 0 ? " · 待同步 \(pending)" : "") +
                (failures > 0 ? " · 下载待重试 \(failures)" : "") + (conflicts > 0 ? " · \(conflicts) 处冲突，两端均保留" : "")
        } catch { vault.libraryStatus = "同步暂停，稍后重试 · "+error.localizedDescription }
    }
    func date(_ s:String) throws -> Date { try PictureTransfer.date(s) }
    func mergeNotes(_ cloud:RemoteLibrary) throws -> Int {
        let n = Notes.shared
        guard !n.busy else { return 0 }
        var rows = n.records, conflicts = 0
        for m in cloud.notes {
            guard UUID(uuidString:m.id) != nil, m.attachments.allSatisfy(Merge.valid) else { throw CocoaError(.fileReadCorruptFile) }
            let old = rows.first{$0.id == m.id}
            if let old {
                if old.version >= m.version { continue }
                if old.syncedAt == nil { conflicts += 1; continue }
            }
            let trashed = cloud.rows["trash:"+m.id]?.value == "1"
            let row = TextNote(id:m.id,title:m.title,deletedAt:old?.deletedAt ?? (trashed ? Date():nil),markdown:m.markdown,tags:m.tags,sourceURL:m.sourceURL,collectedAt:try date(m.collectedAt),modifiedAt:try date(m.modifiedAt),attachments:m.attachments,version:m.version,syncedAt:Date())
            rows.removeAll{$0.id == m.id}
            rows.append(row)
        }
        if rows != n.records {
            let prior = n.records
            n.records = rows.sorted{$0.collectedAt > $1.collectedAt}
            guard n.persist() else { n.records = prior; throw CocoaError(.fileWriteUnknown) }
        }
        return conflicts
    }
    func picture(_ p:RemoteLibrary.Picture,_ i:Int,_ count:Int) async throws -> Int {
        let attachment = Notes.shared.records.contains { $0.attachments.contains(p.digest) } ? Notes.localAttachment(p.digest) : nil
        return try await PictureTransfer.receive(p,model:WebsiteCapture.shared,directory:dir,attachment:attachment,
            busy:{ self.vault.isSyncing(p.digest) }) {
                self.vault.libraryStatus = "正在恢复原图 \(i+1)/\(count)"
                return try await self.fetch("image/"+p.digest)
            }
    }
}

/// Shared by production downloads and the isolated two-library tests.
/// Only the presentation file crosses machines. The first machine's source path
/// and local layer bundle have no meaning on the receiving machine.
@MainActor enum PictureTransfer {
    static func date(_ s:String) throws -> Date {
        let f = ISO8601DateFormatter()
        if let d = f.date(from:s) { return d }
        f.formatOptions.insert(.withFractionalSeconds)
        guard let d = f.date(from:s) else { throw CocoaError(.fileReadCorruptFile) }
        return d
    }
    static func receive(_ p:RemoteLibrary.Picture,model:WebsiteCapture,directory dir:URL,
                        attachment:URL?,busy:() -> Bool,download:() async throws -> Data) async throws -> Int {
        guard Merge.valid(p.digest) else { throw CocoaError(.fileReadCorruptFile) }
        let fm = FileManager.default
        let prior = model.records.first { $0.id == p.digest }
        let ext = ["image/jpeg":"jpg","image/png":"png","image/tiff":"tiff","image/webp":"webp","image/gif":"gif"][p.mime] ?? "png"
        let url = prior.map { URL(fileURLWithPath:$0.file) } ?? dir.appendingPathComponent(p.digest+"."+ext)
        guard url.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path,
              url.deletingPathExtension().lastPathComponent == p.digest,
              !ShotStorage.standard.owns(url) else { throw CocoaError(.fileReadCorruptFile) }
        // Always verify a new download, and also an orphan already on disk.
        let missing = !fm.fileExists(atPath:url.path)
        if missing || prior == nil {
            let data = missing ? try await download() : try ShotRaster.load(url)
            let valid = await Task.detached(priority:.utility) {
                data.count <= ShotRaster.limit && ShotRaster.digest(data) == p.digest && (try? ShotRaster.image(data)) != nil
            }.value
            guard valid else { throw CocoaError(.fileReadCorruptFile) }
            try Task.checkCancellation()
            if missing {
                if fm.fileExists(atPath:url.path) {
                    guard try ShotRaster.load(url) == data else { throw CocoaError(.fileReadCorruptFile) }
                } else { try ShotStorage.create(data,at:url) }
            }
        }
        if let a = attachment, !fm.fileExists(atPath:a.path) {
            let bytes = try ShotRaster.load(url)
            guard ShotRaster.digest(bytes) == p.digest else { throw CocoaError(.fileReadCorruptFile) }
            try fm.createDirectory(at:a.deletingLastPathComponent(),withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            try ShotStorage.create(bytes,at:a)
        }
        guard prior == model.records.first(where:{ $0.id == p.digest }), !busy() else { return 0 }
        if let prior {
            if prior.remoteStamp == p.modifiedAt {
                // A successful repair can clear an earlier local read error.
                if missing, prior.vaultSyncedAt != nil, let i = model.records.firstIndex(where:{ $0.id == p.digest }) {
                    model.records[i].vaultError = nil
                    do { try model.persist() } catch { model.records[i] = prior; throw error }
                }
                return 0
            }
            if let stamp = prior.remoteStamp, let old = try? date(stamp), let fresh = try? date(p.modifiedAt), old > fresh { return 0 }
            if prior.vaultSyncedAt == nil { return 1 }
        }
        var row = try prior ?? CaptureRecord(id:p.digest,source:url.path,file:url.path,name:p.name,created:date(p.collectedAt))
        row.remoteStamp = p.modifiedAt
        row.note = p.note; row.tags = p.tags; row.name = p.name; row.ocrText = p.ocr
        row.vaultSyncedAt = Date(); row.vaultError = nil
        let saved = model.records
        model.records.removeAll { $0.id == p.digest }
        model.records.append(row)
        model.records.sort { $0.created > $1.created }
        do { try model.persist() } catch { model.records = saved; throw error }
        return 0
    }
}
