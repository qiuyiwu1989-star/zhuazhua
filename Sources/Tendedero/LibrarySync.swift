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
    struct Picture: Codable, Equatable {
        let digest, name, note, tags, ocr, collectedAt, modifiedAt, mime: String
    }
    struct Memo: Codable, Equatable {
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
    private var requestedAgain = false
    private var activeRevision = 0
    private var libraryRetry = ImageRetrySchedule()
    private var baseURL:URL { dir.appendingPathComponent("sync-base.json") }
    private var removed:Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey:"libraryRemovals") ?? []) }
        set { UserDefaults.standard.set(Array(newValue),forKey:"libraryRemovals") }
    }
    func mark(_ key:String) { removed.insert(key) }
    func start() {
        Task {
            while !Task.isCancelled {
                await run()
                try? await Task.sleep(nanoseconds: 12_000_000_000)
            }
        }
    }
    func snapshot() throws -> [String:String] {
        let topics = ResearchTopics.shared
        let quotes = HighlightLibrary.shared
        guard WebsiteCapture.shared.syncReadable, Notes.shared.syncReadable else {
            throw CaptureFailure(message:"图片或笔记的本地记录异常，请先检查本机保存状态")
        }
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
        guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { throw CancellationError() }
        var req = try await vault.authorizedRequest(URL(string:"https://qiuyiwu.com/api/zhuazhua/"+path)!, websiteOnly:true)
        guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { throw CancellationError() }
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        }
        let (bytes,response) = try await session.data(for:req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            try vault.checkAuthorization(response,request:req)
            throw CaptureFailure(message:"资料库请求失败 HTTP \(status)，请检查网站登录和网络")
        }
        guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { throw CancellationError() }
        return bytes
    }
    func run(manual:Bool = false) async {
        guard vault.automatic else { return }
        guard !busy else { if manual { requestedAgain = true }; return }
        guard manual || libraryRetry.ready("library") else { return }
        activeRevision = vault.automaticRevision
        busy = true
        vault.checkingLibrary = true
        defer {
            busy = false
            vault.checkingLibrary = false
            if requestedAgain {
                requestedAgain = false
                Task { await self.run(manual:true) }
            }
        }
        if !vault.sessionConnected { _ = await vault.connectWebsite(background:!manual) }
        guard vault.allowsAutomatic(activeRevision) else { return }
        guard vault.sessionConnected else {
            vault.libraryStatus = vault.needsLogin ? "登录网站后恢复跨设备同步" : "暂时无法连接，稍后自动重试"
            vault.libraryIssue = vault.libraryStatus
            return
        }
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
            vault.didVerifyLibrary()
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
                    guard Notes.shared.setTrashed(String(id),trashed:!row.value.isEmpty,fromCloud:true) else { continue }
                    guard Notes.shared.records.contains(where:{$0.id == id && ($0.deletedAt != nil) == !row.value.isEmpty}) else { continue }
                } else { try ResearchTopics.shared.receive(k,row.value) }
                if removed.contains(k) { removed.remove(k) }
                base[k] = row
            }
            if before != base { try JSONEncoder().encode(base).write(to:baseURL,options:.atomic) }
            let notes = Notes.shared
            let images = WebsiteCapture.shared
            let noteConflicts = try notes.receive(cloud)
            var failures = 0, imageConflicts = 0
            for (i,p) in cloud.pictures.enumerated() {
                guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { return }
                do { imageConflicts += try await picture(p,i,cloud.pictures.count) }
                catch is CancellationError { return }
                catch {
                    if !vault.sessionConnected { throw error }
                    failures += 1
                }
            }
            guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { return }
            // Reconcile accepted-but-unacknowledged writes before scheduling any retry.
            if !notes.busy { notes.enqueueAutomatic(force:manual) }
            let retry = images.records.filter { $0.readyForSync && !images.recognizing.contains($0.id) }
            if !retry.isEmpty { vault.enqueue(retry.map(\.id),model:images,automaticRequest:true,forceRetry:manual) }
            let checked = Date()
            vault.lastChecked = checked
            vault.downloadFailures = failures
            vault.changeConflicts = conflicts
            vault.remainingChanges = delta.count - send.count
            vault.libraryIssue = nil
            libraryRetry.clear("library")
            let totalConflicts = conflicts + noteConflicts + imageConflicts
            vault.libraryStatus = "云端图片 \(cloud.pictures.count) · 笔记 \(cloud.notes.count) · 划线 \(cloud.rows.filter{$0.key.hasPrefix("quote:") && !$0.value.value.isEmpty}.count) · \(checked.formatted(date:.omitted,time:.standard))" +
                (failures > 0 ? " · 下载待重试 \(failures)" : "") + (totalConflicts > 0 ? " · \(totalConflicts) 处差异待核对" : "")
        } catch is CancellationError {
            return
        } catch {
            libraryRetry.failed("library")
            vault.libraryIssue = error.localizedDescription
            vault.libraryStatus = "未完成核对，稍后自动重试 · " + error.localizedDescription
        }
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
        guard Merge.valid(p.digest), let fresh = try? date(p.modifiedAt) else { throw CocoaError(.fileReadCorruptFile) }
        let fm = FileManager.default
        let prior = model.records.first { $0.id == p.digest }
        let ext = ["image/jpeg":"jpg","image/png":"png","image/tiff":"tiff","image/webp":"webp","image/gif":"gif"][p.mime] ?? "png"
        let url = prior.map { URL(fileURLWithPath:$0.file) } ?? dir.appendingPathComponent(p.digest+"."+ext)
        guard url.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path,
              OriginalLocation.validName(url, digest:p.digest),
              !ShotStorage.standard.owns(url) else { throw CocoaError(.fileReadCorruptFile) }
        // Always verify a new download, and also an orphan already on disk.
        let missing = !fm.fileExists(atPath:url.path)
        guard missing || OriginalLocation.regularFile(url) else { throw CocoaError(.fileReadCorruptFile) }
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
            if let stamp = prior.remoteStamp, let old = try? date(stamp), old > fresh { return 0 }
            if let current = prior.remoteConflict, let seen = try? date(current.modifiedAt), seen > fresh { return 1 }
            if prior.remoteStamp == p.modifiedAt && prior.remoteConflict == nil && !prior.requiresSync { return 0 }
            let equal = PictureMetadata(prior) == PictureMetadata(p)
            if prior.remoteStamp == p.modifiedAt && !equal && prior.remoteConflict == nil { return 0 }
            if prior.vaultSyncedAt == nil && !equal {
                if prior.remoteConflict != p {
                    try model.updateRecord(prior.id) { $0.remoteConflict = p }
                }
                return 1
            }
            if prior.requiresSync && equal {
                // A server response can be lost after a successful upload.
                // Verify the actual original before turning the local badge green.
                _ = try await Task.detached(priority:.utility) { try prior.verifiedImage() }.value
                guard model.records.first(where:{$0.id == p.digest}) == prior, !busy() else { return 0 }
            }
        }
        var row = try prior ?? CaptureRecord(id:p.digest,source:url.path,file:url.path,name:p.name,created:date(p.collectedAt))
        row.remoteStamp = p.modifiedAt
        row.note = p.note; row.tags = p.tags; row.name = p.name; row.ocrText = p.ocr
        row.vaultSyncedAt = Date(); row.vaultError = nil; row.remoteConflict = nil
        let saved = model.records
        model.records.removeAll { $0.id == p.digest }
        model.records.append(row)
        model.records.sort { $0.created > $1.created }
        do { try model.persist() } catch { model.records = saved; throw error }
        return 0
    }
}
