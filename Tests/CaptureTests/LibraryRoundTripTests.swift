import AppKit
import XCTest
@testable import Tendedero

/// In-memory, revisioned transport. Every request, including image bytes, stays in this process.
private final class ReplicaTransport: URLProtocol {
    static var server: ReplicaServer?
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let server = Self.server else { throw URLError(.cancelled) }
            let (code,data) = try server.reply(request)
            let response = HTTPURLResponse(url:request.url!,statusCode:code,httpVersion:nil,headerFields:nil)!
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self,didFailWithError:error) }
    }
    override func stopLoading() {}
}

private final class ReplicaServer {
    private let lock = NSLock()
    private var rows:[String:Revision] = [:]
    private var notes:[String:RemoteLibrary.Memo] = [:]
    private var pictures:[String:RemoteLibrary.Picture] = [:]
    private var blobs:[String:Data] = [:]
    private var events:[String] = []
    private var refusal = 0
    private var dropNext = false
    private var counter = 0
    var requests:[String] { lock.withLock { events } }
    var writes:[String] { requests.filter { $0.hasPrefix("POST") } }
    func failLibrary(_ code:Int) { lock.withLock { refusal = code } }
    func loseAcknowledgments() { lock.withLock { dropNext = true } }
    func seed(_ key:String,_ revision:Revision) { lock.withLock { rows[key] = revision } }
    func revision(_ key:String) -> Revision? { lock.withLock { rows[key] } }
    private func body(_ request:URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { throw URLError(.cannotDecodeRawData) }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating:0,count:8192)
        var data = Data()
        while true {
            let n = stream.read(&buffer,maxLength:buffer.count)
            guard n >= 0 else { throw URLError(.cannotDecodeRawData) }
            if n == 0 { return data }
            data.append(buffer,count:n)
        }
    }
    func reply(_ request:URLRequest) throws -> (Int,Data) {
        lock.lock()
        defer { lock.unlock() }
        guard let url = request.url, url.scheme == "https", url.host == "qiuyiwu.com",
              request.value(forHTTPHeaderField:"Cookie")?.hasPrefix("qy_session=fixture") == true
        else { throw URLError(.badURL) }
        if url.path == "/api/inside/whoami", request.httpMethod == "GET" {
            events.append("GET whoami")
            return (200,Data(#"{"logged_in":true,"user":"demo-account"}"#.utf8))
        }
        guard url.path.hasPrefix("/api/zhuazhua/") else { throw URLError(.badURL) }
        let path = String(url.path.dropFirst("/api/zhuazhua/".count))
        let post = request.httpMethod == "POST"
        events.append((post ? "POST " : "GET ") + path)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        if path == "metrics" { return (200,Data(#"{"days":7,"items":[]}"#.utf8)) }
        if path == "library" {
            if refusal < 0 { throw URLError(.notConnectedToInternet) }
            if refusal > 0 { return (refusal,Data()) }
            if post {
                for (key,change) in try decoder.decode([String:Revision].self,from:body(request)) {
                    if (rows[key]?.rev ?? 0) == change.rev && rows[key]?.value != change.value {
                        rows[key] = Revision(rev:change.rev + 1,value:change.value)
                    }
                }
            }
            let response = RemoteLibrary(rows:rows,pictures:Array(pictures.values),notes:Array(notes.values))
            return (200,try encoder.encode(response))
        }
        if !post, path.hasPrefix("image/"), let data = blobs[url.lastPathComponent] { return (200,data) }
        guard post, var object = try JSONSerialization.jsonObject(with:body(request)) as? [String:Any] else {
            throw URLError(.badServerResponse)
        }
        func json(_ payload:[String:Any]) throws -> Data { try JSONSerialization.data(withJSONObject:payload) }
        func accept(_ payload:[String:Any]) throws -> (Int,Data) {
            if dropNext { dropNext = false; throw URLError(.networkConnectionLost) }
            return (200,try json(payload))
        }
        if path == "captures", let digest = object["digest"] as? String, let encoded = object["image"] as? String,
           let data = Data(base64Encoded:encoded), ShotRaster.digest(data) == digest {
            let prior = pictures[digest]
            if prior == nil || object["attachmentOnly"] as? Bool != true {
                if let prior, object["baseModified"] as? String != prior.modifiedAt { return (409,Data()) }
                counter += 1
                object["modifiedAt"] = String(format:"2026-12-20T11:00:%02d.003Z",counter)
                object["mime"] = "image/png"
                pictures[digest] = try decoder.decode(RemoteLibrary.Picture.self,from:json(object))
                blobs[digest] = data
            }
            return try accept(["ok":true,"digest":digest,"storage":"cos","modifiedAt":pictures[digest]!.modifiedAt])
        }
        if path == "notes", let id = object["id"] as? String, let version = object["version"] as? Int {
            guard version == (notes[id]?.version ?? 0) else { return (409,Data()) }
            object["version"] = version + 1
            let note = try decoder.decode(RemoteLibrary.Memo.self,from:json(object))
            guard note.attachments.allSatisfy({ blobs[$0] != nil }) else { return (400,Data()) }
            notes[id] = note
            return try accept(["ok":true,"note":object])
        }
        return (404,Data())
    }
}

@MainActor final class LibraryRoundTripTests: XCTestCase {
    @MainActor private final class Desk {
        let home:URL
        let session:URLSession
        let vault:VaultSync
        let images:WebsiteCapture
        let notes:Notes
        let topics:ResearchTopics
        let quotes:HighlightLibrary
        let sync:LibrarySync
        private class CookieJar { var value = "fixture" }
        private let jar = CookieJar()
        func changeSession() { jar.value = "fixture-other" }

        init() {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            home = root
            let prefs = UserDefaults(suiteName: UUID().uuidString)!
            prefs.set(true,forKey:"vaultAutomatic")
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil; config.urlCache = nil
            config.protocolClasses = [ReplicaTransport.self]
            session = URLSession(configuration:config)
            let cookieSource:() async -> [HTTPCookie] = { [jar] in
                [HTTPCookie(properties:[.domain:"qiuyiwu.com",.path:"/",.name:"qy_session",.value:jar.value,.secure:"TRUE"])!]
            }
            vault = VaultSync(preferences:prefs,session:session,deviceURL:root.appendingPathComponent("empty"),cookies:cookieSource)
            images = WebsiteCapture(storage:root,preferences:prefs,session:session,cookies:cookieSource)
            notes = Notes(directory:root,session:session,telemetryEnabled:false,vault:vault)
            topics = ResearchTopics(directory:root)
            quotes = HighlightLibrary(folder:root.appendingPathComponent("Highlights"),home:root)
            quotes.reload(resolve:false)
            sync = LibrarySync(vault:vault,images:images,notes:notes,topics:topics,quotes:quotes,
                               directory:root,preferences:prefs,session:session)
        }
        func cycle() async throws {
            await sync.run(manual:true)
            for _ in 0..<300 {
                if !notes.busy && !vault.busy && !vault.checkingLibrary { return }
                try await Task.sleep(for:.milliseconds(10))
            }
            XCTFail("Timed out draining the local queues")
        }
    }

    private func fixture() -> (ReplicaServer,Desk,Desk) {
        let server = ReplicaServer()
        ReplicaTransport.server = server
        let a = Desk(), b = Desk()
        let sessions = [a.session,b.session], folders = [a.home,b.home]
        addTeardownBlock {
            for session in sessions { session.invalidateAndCancel() }
            ReplicaTransport.server = nil
            for root in folders { try? FileManager.default.removeItem(at:root) }
        }
        return (server,a,b)
    }
    private func png(_ red:CGFloat) throws -> Data {
        let context = try XCTUnwrap(ShotDrawing.context(width:120,height:90))
        context.setFillColor(CGColor(srgbRed:red,green:0,blue:1,alpha:1))
        context.fill(CGRect(x:0,y:0,width:120,height:90))
        return try ShotRaster.png(XCTUnwrap(context.makeImage()))
    }

    func testTwoLibrariesExchangePicturesAttachmentsNotesTopicsAndTrash() async throws {
        let (server,a,b) = fixture()
        let image = try png(0.9), attachment = try png(0.2)
        let photo = try a.images.store(image,source:nil,name:"窗景.png",origin:nil,allowAutomatic:false)
        XCTAssertTrue(a.notes.create("周五记录",title:"讨论"))
        let id = try XCTUnwrap(a.notes.selected)
        a.notes.attachImageData(attachment,id:id)
        let quote = try a.quotes.add("先看原话",source:"讨论",resolve:false).0
        let key = "picture:" + photo.id
        let topic = try XCTUnwrap(a.topics.create("现场",including:[key,"note:"+id,"quote:"+quote.id]))
        XCTAssertTrue(a.topics.toggleFavorite(key))
        try await a.cycle()
        XCTAssertTrue(a.vault.libraryVerified)
        XCTAssertEqual(Array(server.requests.prefix(2)),["GET metrics","GET library"])
        try await b.cycle()
        XCTAssertNil(a.vault.libraryIssue)
        XCTAssertNil(b.vault.libraryIssue)
        XCTAssertEqual(b.vault.downloadFailures,0)
        let remote = try XCTUnwrap(b.images.records.first { $0.id == photo.id })
        XCTAssertEqual(try remote.verifiedImage(),image)
        XCTAssertFalse(remote.file == photo.file)
        XCTAssertEqual(b.notes.records.first?.id,id)
        XCTAssertEqual(b.notes.records.first?.version,1)
        let aid = try XCTUnwrap(b.notes.records.first?.attachments.first)
        XCTAssertEqual(try Data(contentsOf:b.notes.attachmentURL(aid)),attachment)
        XCTAssertEqual(b.quotes.record(quote.id)?.text,quote.text)
        XCTAssertEqual(b.topics.memberships[key],[topic])
        XCTAssertTrue(b.topics.favorites.contains(key))
        XCTAssertTrue(b.images.edit(photo.id,note:"B 的备注",tags:"蓝"))
        var note = try XCTUnwrap(b.notes.records.first)
        note.markdown += "\n第二行"
        b.notes.edit(note)
        XCTAssertTrue(b.quotes.annotate(quote.id,note:"第二台电脑"))
        XCTAssertTrue(b.topics.toggleFavorite(key))
        try await b.cycle()
        try await a.cycle()
        XCTAssertEqual(a.images.records.first { $0.id == photo.id }?.note,"B 的备注")
        XCTAssertEqual(a.notes.records.first?.markdown,note.markdown)
        XCTAssertEqual(a.notes.records.first?.version,2)
        XCTAssertEqual(a.quotes.record(quote.id)?.note,"第二台电脑")
        XCTAssertFalse(a.topics.favorites.contains(key))
        XCTAssertTrue(a.notes.setTrashed(id,trashed:true))
        try await a.cycle()
        try await b.cycle()
        XCTAssertNotNil(b.notes.records.first?.deletedAt)
        XCTAssertTrue(b.notes.setTrashed(id,trashed:false))
        try await b.cycle()
        try await a.cycle()
        XCTAssertNil(a.notes.records.first?.deletedAt)
        XCTAssertEqual(a.notes.records.first?.version,2)
        let writes = server.writes
        try await b.cycle()
        try await a.cycle()
        XCTAssertEqual(server.writes,writes)
        XCTAssertEqual(a.images.records.count,2)
        XCTAssertEqual(b.images.records.count,2)
    }

    func testInboxAccessCannotPublishBeforeLibraryVerificationOrAfterSessionChange() async throws {
        let (server,a,_) = fixture()
        _ = try a.quotes.add("仅本地",source:"摘录",resolve:false)
        XCTAssertTrue(a.notes.create("不允许外发"))
        _ = try a.images.store(png(1),source:nil,name:"封面.png",origin:nil,allowAutomatic:false)
        server.failLibrary(403)
        try await a.cycle()
        XCTAssertTrue(server.writes.isEmpty)
        XCTAssertFalse(a.vault.libraryVerified)
        XCTAssertTrue(a.vault.needsLogin)
        XCTAssertNotNil(a.vault.libraryIssue)
        server.failLibrary(0)
        try await a.cycle()
        XCTAssertTrue(a.vault.libraryVerified)
        XCTAssertFalse(a.vault.needsLogin)
        XCTAssertEqual(server.writes.count,3)
        let writes = server.writes
        XCTAssertTrue(a.notes.create("切换账户后暂停"))
        _ = try a.quotes.add("重新登录",source:"测试",resolve:false)
        a.changeSession()
        server.failLibrary(401)
        try await a.cycle()
        XCTAssertEqual(server.writes,writes)
        XCTAssertFalse(a.vault.libraryVerified)
        XCTAssertNil(a.notes.records.first?.syncedAt)
    }

    func testInterruptedUploadsReconcileWithoutDuplicateWrites() async throws {
        let (server,a,b) = fixture()
        server.failLibrary(-1)
        let photo = try a.images.store(png(1),source:nil,name:"重试.png",origin:nil,allowAutomatic:false)
        try await a.cycle()
        XCTAssertNotNil(a.vault.libraryIssue)
        XCTAssertTrue(server.writes.isEmpty)
        server.failLibrary(0)
        server.loseAcknowledgments()
        try await a.cycle()
        XCTAssertEqual(server.writes,["POST captures"])
        XCTAssertNil(a.images.records.first?.vaultSyncedAt)
        try await a.cycle()
        XCTAssertNotNil(a.images.records.first?.vaultSyncedAt)
        XCTAssertEqual(server.writes,["POST captures"])
        server.loseAcknowledgments()
        XCTAssertTrue(a.notes.create("丢失回执"))
        try await a.cycle()
        XCTAssertNil(a.notes.records.first?.syncedAt)
        try await a.cycle()
        XCTAssertNotNil(a.notes.records.first?.syncedAt)
        try await b.cycle()
        XCTAssertEqual(server.writes,["POST captures","POST notes"])
        XCTAssertEqual(b.images.records.first?.id,photo.id)
        XCTAssertEqual(b.notes.records.first?.version,1)
        XCTAssertNil(b.notes.records.first?.remoteConflict)
    }

    func testSimultaneousEditsHoldForReview() async throws {
        let (server,a,b) = fixture()
        let photo = try a.images.store(png(0.5),source:nil,name:"双端.png",origin:nil,allowAutomatic:false)
        XCTAssertTrue(a.notes.create("初稿"))
        let topic = try XCTUnwrap(a.topics.create("原题"))
        try await a.cycle()
        try await b.cycle()
        for (desk,name) in [(a,"甲"),(b,"乙")] {
            var note = try XCTUnwrap(desk.notes.records.first)
            note.markdown = name
            desk.notes.edit(note)
            XCTAssertTrue(desk.images.edit(photo.id,note:name,tags:""))
            XCTAssertTrue(desk.topics.rename(topic,to:name))
        }
        try await a.cycle()
        try await b.cycle()
        XCTAssertEqual(b.notes.records.first?.remoteConflict?.markdown,"甲")
        XCTAssertEqual(b.notes.records.first?.markdown,"乙")
        XCTAssertEqual(b.images.records.first?.remoteConflict?.note,"甲")
        XCTAssertEqual(b.images.records.first?.note,"乙")
        XCTAssertEqual(b.topics.topics.first?.name,"乙")
        XCTAssertEqual(b.vault.changeConflicts,1)
        let writes = server.writes
        try await b.cycle()
        XCTAssertEqual(server.writes,writes)
        XCTAssertEqual(b.vault.changeConflicts,1)
        XCTAssertTrue(b.notes.separateVersions(try XCTUnwrap(b.notes.records.first)))
        XCTAssertTrue(b.images.resolve(try XCTUnwrap(b.images.records.first),useCloud:false))
        try await b.cycle()
        try await a.cycle()
        XCTAssertEqual(Set(a.notes.records.map(\.markdown)),["甲","乙"])
        XCTAssertEqual(a.images.records.first?.note,"乙")
    }

    func testReviewGuardsAgainstStaleChoicesAndBacksUpBothVersions() async throws {
        let (_,a,b) = fixture()
        let q = try a.quotes.add("讨论的原句",source:"讨论",resolve:false).0
        let topic = try XCTUnwrap(a.topics.create("原题"))
        try await a.cycle()
        try await b.cycle()
        XCTAssertTrue(a.quotes.annotate(q.id,note:"甲的批注"))
        XCTAssertTrue(b.quotes.annotate(q.id,note:"乙的批注"))
        XCTAssertTrue(a.topics.rename(topic,to:"甲的主题"))
        XCTAssertTrue(b.topics.rename(topic,to:"乙的主题"))
        try await a.cycle()
        try await b.cycle()
        XCTAssertEqual(b.vault.differences.count,2)
        let first = try XCTUnwrap(b.vault.differences.first { $0.key == "quote:"+q.id })
        XCTAssertEqual(first.fields(first.local)[2],"乙的批注")
        XCTAssertEqual(first.fields(first.cloud.value)[2],"甲的批注")
        XCTAssertTrue(b.quotes.annotate(q.id,note:"乙更新了批注"))
        XCTAssertThrowsError(try b.sync.resolve(first,useCloud:true))
        XCTAssertNil(b.vault.reviewBackup)
        try await b.cycle()
        let next = try XCTUnwrap(b.vault.differences.first { $0.key == first.key })
        try b.sync.resolve(next,useCloud:true)
        XCTAssertEqual(b.quotes.record(q.id)?.note,"甲的批注")
        let backup = try XCTUnwrap(b.vault.reviewBackup)
        let saved = try JSONDecoder().decode(LibraryDifference.self,from:Data(contentsOf:backup))
        XCTAssertEqual(saved,next)
        XCTAssertEqual(saved.fields(saved.local)[2],"乙更新了批注")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath:backup.path)[.posixPermissions] as? Int,0o600)
        let decision = try XCTUnwrap(b.vault.differences.first)
        try b.sync.resolve(decision,useCloud:false)
        XCTAssertThrowsError(try b.sync.resolve(decision,useCloud:true))
        XCTAssertTrue(b.vault.differences.isEmpty)
        try await b.cycle()
        try await a.cycle()
        XCTAssertEqual(a.topics.topics.first?.name,"乙的主题")
        XCTAssertEqual(a.quotes.record(q.id)?.note,"甲的批注")
    }

    func testUnrecognizedKeysAndMalformedRecordsDoNotBlockValidItems() async throws {
        let (server,a,b) = fixture()
        let path = a.home.appendingPathComponent("personal.png").path
        XCTAssertTrue(a.topics.toggleFavorite(path))
        let id = try XCTUnwrap(a.topics.create("保留原件",including:[path]))
        XCTAssertTrue(a.topics.updateProgress(id,judgment:"可同步",question:"",evidenceID:path))
        let snapshot = try a.sync.snapshot()
        XCTAssertFalse(snapshot.keys.contains { $0.contains(path) })
        let serialized = try XCTUnwrap(snapshot["topic:"+id])
        XCTAssertNil(try decodeSync(ResearchTopic.self,serialized).progress?.evidenceID)
        XCTAssertEqual(a.topics.topics.first?.progress?.evidenceID,path)
        XCTAssertThrowsError(try a.topics.receive("group","1"))
        XCTAssertThrowsError(try a.topics.receive("star:bad:path","1"))
        server.seed("topic",Revision(rev:2,value:"invalid"))
        server.seed("star:note:"+UUID().uuidString.lowercased(),Revision(rev:1,value:"invalid"))
        server.seed("trash:../../",Revision(rev:1,value:"1"))
        server.seed("quote:"+UUID().uuidString.lowercased(),Revision(rev:1,value:"damaged"))
        XCTAssertTrue(a.notes.create("不受损坏数据影响"))
        try await a.cycle()
        try await b.cycle()
        XCTAssertNotNil(b.vault.libraryIssue)
        XCTAssertTrue(b.topics.favorites.isEmpty)
        XCTAssertTrue(b.topics.memberships.isEmpty)
        XCTAssertEqual(b.topics.topics.first?.id,id)
        XCTAssertEqual(b.notes.records.first?.markdown,"不受损坏数据影响")
        XCTAssertNil(server.revision("star:"+path))
        XCTAssertTrue(a.topics.favorites.contains(path))
    }

    func testDifferentTopicsWithSameNameStaySeparateAndConverge() async throws {
        let (server,a,b) = fixture()
        let aQuote = try a.quotes.add("凌晨",source:"现场",resolve:false).0
        let bQuote = try b.quotes.add("傍晚",source:"现场",resolve:false).0
        let first = try XCTUnwrap(a.topics.create("现场",including:["quote:"+aQuote.id]))
        let second = try XCTUnwrap(b.topics.create("现场",including:["quote:"+bQuote.id]))
        XCTAssertTrue(a.topics.updateProgress(first,judgment:"第一条",question:"明天呢"))
        XCTAssertTrue(b.topics.updateProgress(second,judgment:"第二条",question:"后天呢"))
        for _ in 0..<3 { try await a.cycle(); try await b.cycle() }
        for desk in [a,b] {
            XCTAssertNil(desk.vault.libraryIssue)
            XCTAssertEqual(Set(desk.topics.topics.map(\.id)),[first,second])
            XCTAssertEqual(Set(desk.topics.topics.map(\.name)).count,2)
            XCTAssertTrue(desk.topics.topics.contains { $0.name == "现场" })
            XCTAssertEqual(desk.topics.topics.first { $0.id == first }?.progress?.judgment,"第一条")
            XCTAssertEqual(desk.topics.topics.first { $0.id == second }?.progress?.judgment,"第二条")
            XCTAssertEqual(desk.topics.memberships["quote:"+aQuote.id],[first])
            XCTAssertEqual(desk.topics.memberships["quote:"+bQuote.id],[second])
            XCTAssertEqual(ResearchTopics(directory:desk.home).topics,desk.topics.topics)
        }
        XCTAssertEqual(a.topics.topics.sorted { $0.id < $1.id },b.topics.topics.sorted { $0.id < $1.id })
        let writes = server.writes
        try await a.cycle()
        try await b.cycle()
        XCTAssertEqual(server.writes,writes)
        let aliased = try XCTUnwrap(a.topics.topics.first { $0.name != "现场" })
        XCTAssertTrue(a.topics.rename(aliased.id,to:"现场观察"))
        try await a.cycle()
        try await b.cycle()
        XCTAssertEqual(Set(b.topics.topics.map(\.name)),["现场","现场观察"])
        XCTAssertEqual(b.topics.syncTopics.first { $0.id == aliased.id }?.name,"现场观察")
    }

    func testNewerRemoteDecisionReopensReviewInsteadOfOverwriting() async throws {
        let (_,a,b) = fixture()
        let id = try XCTUnwrap(a.topics.create("原版"))
        try await a.cycle()
        try await b.cycle()
        XCTAssertTrue(a.topics.rename(id,to:"云端二版"))
        XCTAssertTrue(b.topics.rename(id,to:"本机二版"))
        try await a.cycle()
        try await b.cycle()
        let decision = try XCTUnwrap(b.vault.differences.first)
        XCTAssertTrue(a.topics.rename(id,to:"云端三版"))
        try await a.cycle()
        try b.sync.resolve(decision,useCloud:false)
        try await b.cycle()
        XCTAssertEqual(b.topics.topics.first?.name,"本机二版")
        XCTAssertEqual(a.topics.topics.first?.name,"云端三版")
        let next = try XCTUnwrap(b.vault.differences.first)
        XCTAssertEqual(next.fields(next.cloud.value)[1],"云端三版")
        XCTAssertEqual(next.cloud.rev,3)
    }

    func testPausedVerificationReadsAccountAndLibraryWithoutLocalMergeOrPublication() async throws {
        let (server,a,b) = fixture()
        XCTAssertTrue(b.notes.create("另一台 Mac 的笔记"))
        try await b.cycle()
        let baseline = server.requests.count
        a.vault.automatic = false
        _ = try a.images.store(png(0.4),source:nil,name:"草图.png",origin:nil,allowAutomatic:false)
        XCTAssertTrue(a.notes.create("本机草稿"))
        let before = a.notes.records
        let verified = await a.sync.verifyConnection()
        XCTAssertTrue(verified)
        XCTAssertEqual(a.vault.accountName,"demo-account")
        XCTAssertFalse(a.vault.automatic)
        XCTAssertTrue(a.vault.libraryVerified)
        XCTAssertNotNil(a.vault.accessCheckedAt)
        XCTAssertNil(a.vault.lastChecked)
        XCTAssertEqual(Array(server.requests.dropFirst(baseline)),["GET metrics","GET whoami","GET library"])
        XCTAssertEqual(a.notes.records,before)
        XCTAssertNil(a.images.records.first?.vaultSyncedAt)
        XCTAssertFalse(FileManager.default.fileExists(atPath:a.home.appendingPathComponent("sync-base.json").path))
        a.vault.automatic = true
        try await a.cycle()
        XCTAssertEqual(a.notes.records.count,2)
        XCTAssertNotNil(a.images.records.first?.vaultSyncedAt)
    }

    func testPausedVerificationSeparatesNetworkErrorAndAuthorizationAndClearsStaleIdentity() async throws {
        let (server,a,_) = fixture()
        a.vault.automatic = false
        server.failLibrary(-1)
        var connected = await a.sync.verifyConnection()
        XCTAssertFalse(connected)
        XCTAssertFalse(a.vault.libraryVerified)
        XCTAssertNotNil(a.vault.accessIssue)
        XCTAssertTrue(a.vault.sessionConnected)
        XCTAssertFalse(a.vault.needsLogin)
        for code in [403,401] {
            server.failLibrary(code)
            connected = await a.sync.verifyConnection()
            XCTAssertFalse(connected)
            XCTAssertTrue(a.vault.needsLogin)
            XCTAssertFalse(a.vault.sessionConnected)
            XCTAssertNil(a.vault.accountName)
            XCTAssertTrue(a.vault.connectionMessage.contains(code == 403 ? "权限" : "过期"))
        }
        server.failLibrary(0)
        connected = await a.sync.verifyConnection()
        XCTAssertTrue(connected)
        XCTAssertNil(a.vault.accessIssue)
        XCTAssertEqual(a.vault.accountName,"demo-account")
        a.changeSession()
        await a.vault.refreshAccount(a.images)
        XCTAssertNil(a.vault.accountName)
        XCTAssertFalse(a.vault.libraryVerified)
        XCTAssertTrue(server.writes.isEmpty)
    }

    func testExplicitSignOutPausesBothPathsAndKeepsAllLocalRecords() async throws {
        let (server,a,_) = fixture()
        let ok = await a.sync.verifyConnection()
        XCTAssertTrue(ok)
        a.images.selectedFolder = "old-folder"
        a.images.automatic = true
        XCTAssertTrue(a.notes.create("本机草稿"))
        _ = try a.images.store(png(0.7),source:nil,name:"保留.png",origin:nil,allowAutomatic:false)
        a.images.pauseWorkspace()
        a.vault.didSignOut()
        try await a.cycle()
        XCTAssertFalse(a.images.automatic)
        XCTAssertTrue(a.images.selectedFolder.isEmpty)
        XCTAssertFalse(a.vault.automatic)
        XCTAssertNil(a.vault.accountName)
        XCTAssertNil(a.vault.accessCheckedAt)
        XCTAssertFalse(a.vault.libraryVerified)
        XCTAssertFalse(a.vault.sessionConnected)
        XCTAssertNil(a.vault.lastChecked)
        XCTAssertEqual(a.notes.records.count,1)
        XCTAssertTrue(a.images.records.first?.originalAvailable == true)
        XCTAssertTrue(server.writes.isEmpty)
    }
}
