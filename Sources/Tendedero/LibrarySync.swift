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
struct RemoteLibrary: Codable {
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
    static let shared = LibrarySync(vault:.shared, images:.shared, notes:.shared,
                                    topics:.shared, quotes:.shared,
                                    directory:WebsiteCapture.directory, preferences:.standard)
    let vault:VaultSync
    let images:WebsiteCapture
    let notes:Notes
    private let topics:ResearchTopics
    private let quotes:HighlightLibrary
    private let dir:URL
    private let preferences:UserDefaults
    private let session:URLSession
    private let ledger:LocalLedger
    init(vault:VaultSync, images:WebsiteCapture, notes:Notes, topics:ResearchTopics,
         quotes:HighlightLibrary, directory:URL, preferences:UserDefaults, session:URLSession? = nil) {
        self.vault = vault; self.images = images; self.notes = notes
        self.topics = topics; self.quotes = quotes
        self.dir = directory; self.preferences = preferences
        self.ledger = LocalLedger(directory.appendingPathComponent("sync-base.json"))
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        self.session = session ?? URLSession(configuration:config,delegate:CaptureRedirects(),delegateQueue:nil)
        let markRemoval: (String) -> Void = { [weak self] key in self?.mark(key) }
        notes.markRemoval = markRemoval
        topics.markRemoval = markRemoval
        quotes.markRemoval = markRemoval
        notes.attachmentSource = { [weak images] digest in images?.records.first { $0.id == digest } }
    }
    private var busy = false
    private var requestedAgain = false
    private var activeRevision = 0
    private var libraryRetry = ImageRetrySchedule()
    private var removed:Set<String> {
        get { Set(preferences.stringArray(forKey:"libraryRemovals") ?? []) }
        set { preferences.set(Array(newValue),forKey:"libraryRemovals") }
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
        guard images.syncReadable, notes.syncReadable else {
            throw CaptureFailure(message:"图片或笔记的本地记录异常，请先检查本机保存状态")
        }
        guard topics.syncReadable, quotes.error.isEmpty else { throw CaptureFailure(message:"本机主题或划线读取异常，已暂停同步") }
        var out = [String:String]()
        for var q in quotes.items {
            q.matchState = nil
            q.context = nil
            out["quote:"+q.id] = try encodeSync(q)
        }
        for t in topics.syncTopics { out["topic:"+t.id] = try encodeSync(t) }
        for k in topics.favorites { out["star:"+k] = "1" }
        for (k,ids) in topics.memberships { for id in ids { out["group:"+id+":"+k] = "1" } }
        for n in notes.records where n.deletedAt != nil { out["trash:"+n.id] = "1" }
        return out.filter { Merge.validKey($0.key) }
    }
    /// A paused library may be checked explicitly. No local snapshot, ledger update,
    /// merge, attachment fetch or queued write is allowed on this path.
    @discardableResult
    func verifyConnection() async -> Bool {
        guard !busy, vault.startVerification() else { return false }
        defer { vault.finishVerification() }
        let automatic = vault.automatic
        guard await vault.connectWebsite() else { return false }
        let revision = vault.automaticRevision
        await vault.refreshAccount(images)
        guard vault.sessionConnected, vault.automaticRevision == revision,
              automatic == vault.automatic, !Task.isCancelled else { return false }
        if automatic {
            await run(manual:true)
            return vault.sessionConnected && vault.libraryVerified && vault.libraryIssue == nil
        }
        do {
            let url = URL(string:"https://qiuyiwu.com/api/zhuazhua/library")!
            var request = try await vault.authorizedRequest(url,websiteOnly:true)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            guard vault.automaticRevision == revision, vault.sessionConnected else { return false }
            let (bytes,response) = try await session.data(for:request)
            guard vault.automaticRevision == revision, vault.sessionConnected, !Task.isCancelled else { return false }
            try vault.checkAuthorization(response,request:request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw CaptureFailure(message:"个人库暂时不可用，请稍后重新验证")
            }
            _ = try decodeLibrary(bytes)
            vault.didVerifyLibrary()
            return true
        } catch {
            if vault.automaticRevision == revision, vault.sessionConnected {
                vault.libraryUnavailable("暂时无法验证个人库 · " + error.localizedDescription)
            }
            return false
        }
    }

    private func fetch(_ path:String, body:Data? = nil) async throws -> Data {
        guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { throw CancellationError() }
        var req = try await vault.authorizedRequest(URL(string:"https://qiuyiwu.com/api/zhuazhua/"+path)!, websiteOnly:true)
        guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { throw CancellationError() }
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let body {
            guard vault.libraryVerified else { throw CancellationError() }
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
    private func exchange(_ changes:[String:Revision]) async throws -> RemoteLibrary {
        let bytes = try await fetch("library",body:changes.isEmpty ? nil : try JSONEncoder().encode(changes))
        let result = try decodeLibrary(bytes)
        vault.didVerifyLibrary()
        return result
    }
    private func decodeLibrary(_ bytes:Data) throws -> RemoteLibrary {
        let result = try JSONDecoder().decode(RemoteLibrary.self,from:bytes)
        guard Set(result.notes.map(\.id)).count == result.notes.count,
              Set(result.pictures.map(\.digest)).count == result.pictures.count else {
            throw CaptureFailure(message:"返回的资料标识有重复，已保留本机内容")
        }
        return result
    }

    private func apply(_ key:String, _ row:Revision) throws -> Bool {
        guard Merge.validKey(key) else { return false }
        let id = key.components(separatedBy:":")[1]
        if key.hasPrefix("quote:") { try quotes.receive(id,row.value) }
        else if key.hasPrefix("trash:") {
            guard !notes.busy, notes.records.contains(where:{$0.id == id}),
                  notes.setTrashed(id,trashed:!row.value.isEmpty,fromCloud:true) else { return false }
        } else {
            if key.hasPrefix("group:"), !row.value.isEmpty, !topics.topics.contains(where:{$0.id == id}) { return false }
            try topics.receive(key,row.value)
        }
        return true
    }

    /// A choice can advance only the exact base the comparison was opened against.
    /// A newer server edit will cause a new comparison, not an unconditional write.
    func resolve(_ difference:LibraryDifference,useCloud:Bool) throws {
        let key = difference.key
        guard !busy, !notes.busy, vault.differences.contains(difference),
              try snapshot()[key] == difference.local else {
            throw CaptureFailure(message:"内容正在更新或已经改变，请稍后重新核对")
        }
        var base = try ledger.load([String:Revision].self) ?? [:]
        guard base[key] == difference.base, Merge.readable(key,difference.cloud) else {
            throw CaptureFailure(message:"版本已改变，请重新核对")
        }
        let folder = dir.appendingPathComponent("SyncVersions.noindex",isDirectory:true)
        try ShotStorage(root:folder).prepare(folder)
        let backup = folder.appendingPathComponent(UUID().uuidString + ".json")
        try ShotStorage.create(JSONEncoder().encode(difference),at:backup)
        vault.reviewBackup = backup
        if useCloud, try !apply(key,difference.cloud) {
            throw CaptureFailure(message:"相关内容尚未准备好，请稍后重试")
        }
        base[key] = difference.cloud
        try ledger.save(base)
        if useCloud || difference.local != nil { removed.remove(key) } else { removed.insert(key) }
        vault.differences.removeAll { $0.key == key }
        vault.reviewNotice = useCloud ? "已采用云端版本" : "已保留本机版本，按同步设置提交"
    }

    func run(manual:Bool = false) async {
        guard vault.automatic, manual || !vault.verifyingAccess else { return }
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
            var base = try ledger.load([String:Revision].self) ?? [:]
            let local = try snapshot()
            var deleted = removed
            for k in base.keys where k.hasPrefix("star:") || k.hasPrefix("group:") { deleted.insert(k) }
            let delta = Merge.changes(local,base:base,removed:deleted).filter { Merge.validKey($0.key) }
            let held = Set(vault.differences.filter { base[$0.key] == $0.base }.map(\.key))
            var send = [String:Revision](), size = 0, oversized = 0
            for (k,v) in delta.sorted(by:{$0.key < $1.key}) where !held.contains(k) {
                if v.value.utf8.count > 1_400_000 { oversized += 1; continue }
                size += k.utf8.count + v.value.utf8.count + 64
                if size > 2_800_000 { break }
                send[k] = v
            }
            // Metrics access does not imply library ownership. Perform a read-only
            // handshake first, even when an offline Mac already has local edits.
            if !vault.libraryVerified && !send.isEmpty { _ = try await exchange([:]) }
            let cloud = try await exchange(send)
            let latest = try snapshot()
            var differences:[LibraryDifference] = []
            var skipped = 0
            let before = base
            var removals = removed
            let removedBefore = removals
            for k in cloud.rows.keys.sorted(by:{($0.hasPrefix("topic:") ? 0:1,$0) < ($1.hasPrefix("topic:") ? 0:1,$1)}) {
                guard let row = cloud.rows[k], Merge.validKey(k), row.rev > 0,
                      row.rev >= (base[k]?.rev ?? 0) else { skipped += 1; continue }
                let prior = base[k]
                guard (prior?.rev != row.rev || prior?.value == row.value),
                      (prior == row || Merge.readable(k,row)) else { skipped += 1; continue }
                // An edit during upload must retain the acknowledged base for its next revision.
                if latest[k] != local[k] {
                    if send[k]?.value == row.value { base[k] = row }
                    continue
                }
                if row.value == (latest[k] ?? "") {
                    base[k] = row
                    removals.remove(k)
                    continue
                }
                if removals.contains(k) && delta[k] == nil { continue }
                if delta[k] != nil {
                    if row.rev != prior?.rev {
                        differences.append(LibraryDifference(key:k,local:latest[k],base:prior,cloud:row))
                    }
                    continue
                }
                do {
                    guard try apply(k,row) else { continue }
                } catch {
                    // A single unreadable entry must not stall unrelated downloads.
                    skipped += 1
                    continue
                }
                removals.remove(k)
                base[k] = row
            }
            if before != base { try ledger.save(base) }
            if removedBefore != removals || removed != removals { removed = removals }
            let noteConflicts = try notes.receive(cloud)
            var failures = 0, imageConflicts = 0
            let attachments = Set(notes.records.flatMap(\.attachments))
            let prior = images.records
            let checkedIDs = await OriginalAudit.unchanged(cloud.pictures,local:prior,directory:dir,attachments:attachments)
            try Task.checkCancellation()
            let unchanged = prior == images.records ? checkedIDs : []
            for (i,p) in cloud.pictures.enumerated() where !unchanged.contains(p.digest) {
                guard vault.allowsAutomatic(activeRevision), vault.sessionConnected else { return }
                do { imageConflicts += try await picture(p,i,cloud.pictures.count,attachments:attachments) }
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
            vault.differences = differences
            let conflicts = differences.count
            vault.remainingChanges = delta.keys.filter { !held.contains($0) && send[$0] == nil }.count
            vault.libraryIssue = skipped + oversized > 0 ?
                "有 \(skipped) 条云端记录待检查，\(oversized) 条本机内容超过大小限制。其他内容已继续核对。" : nil
            libraryRetry.clear("library")
            let totalConflicts = conflicts + noteConflicts + imageConflicts
            vault.libraryStatus = "云端图片 \(cloud.pictures.count) · 笔记 \(cloud.notes.count) · 划线 \(cloud.rows.filter{$0.key.hasPrefix("quote:") && !$0.value.value.isEmpty}.count) · \(checked.formatted(date:.omitted,time:.standard))" +
                (failures > 0 ? " · 下载待重试 \(failures)" : "") + (totalConflicts > 0 ? " · \(totalConflicts) 处差异待核对" : "") +
                (vault.libraryIssue.map { " · " + $0 } ?? "")
        } catch is CancellationError {
            return
        } catch {
            libraryRetry.failed("library")
            vault.libraryIssue = error.localizedDescription
            vault.libraryStatus = "未完成核对，稍后自动重试 · " + error.localizedDescription
        }
    }
    private func picture(_ p:RemoteLibrary.Picture,_ i:Int,_ count:Int,attachments:Set<String>) async throws -> Int {
        let attachment = attachments.contains(p.digest) ? notes.attachmentURL(p.digest) : nil
        return try await PictureTransfer.receive(p,model:images,directory:dir,attachment:attachment,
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
        if !missing, let prior {
            let status = await Task.detached(priority:.utility) {
                OriginalAudit.inspect(prior,directory:dir)
            }.value
            guard status == .verified else {
                model.objectWillChange.send()
                throw CaptureFailure(message:"原图内容与记录不一致，已保留本机文件")
            }
        }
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
                if prior != nil {
                    model.auditReport = nil
                    model.objectWillChange.send()
                }
            }
        }
        if let a = attachment, !fm.fileExists(atPath:a.path) {
            let folder = a.deletingLastPathComponent()
            guard folder.standardizedFileURL.path == dir.appendingPathComponent("note-attachments").standardizedFileURL.path else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let bytes = try await Task.detached(priority:.utility) {
                let data = try ShotRaster.load(url)
                guard ShotRaster.digest(data) == p.digest else { throw CocoaError(.fileReadCorruptFile) }
                return data
            }.value
            try ShotStorage(root:folder).prepare(folder)
            try ShotStorage.create(bytes,at:a)
            model.objectWillChange.send()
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
            // The file was verified above, including after a lost acknowledgment.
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
