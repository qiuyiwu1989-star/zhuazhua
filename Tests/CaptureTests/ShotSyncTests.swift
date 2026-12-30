import AppKit
import XCTest
@testable import Tendedero

/// All requests are intercepted. The standalone runner also denies outbound network.
@MainActor final class ShotSyncTests:XCTestCase {
    struct Fixture {
        let vault:VaultSync
        let model:WebsiteCapture
        let root:URL
        let row:CaptureRecord
        let png:Data
    }
    private func fixture(automatic:Bool = false) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set(automatic,forKey:"vaultAutomatic")
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil; config.urlCache = nil
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration:config)
        let auth = HTTPCookie(properties:[.domain:"qiuyiwu.com",.path:"/",.name:"session",.value:"synthetic",.secure:"TRUE"])!
        let vault = VaultSync(preferences:prefs,session:session,deviceURL:root.appendingPathComponent("fake-token"),cookies:{ [auth] })
        let model = WebsiteCapture(storage:root,preferences:prefs,session:session,cookies:{ [auth] })
        addTeardownBlock {
            session.invalidateAndCancel()
            StubProtocol.handler = nil
            try? FileManager.default.removeItem(at:root)
        }
        let ctx = try XCTUnwrap(ShotDrawing.context(width:320,height:180))
        ctx.setFillColor(CGColor(srgbRed:1,green:0,blue:0,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:320,height:180))
        let base = try XCTUnwrap(ctx.makeImage())
        let cover = ShotMark(tool:.cover,ink:.black,weight:3,points:[.zero,.init(x:222,y:111)])
        let png = try ShotRaster.png(ShotDrawing.render(base,marks:[cover]))
        let info = ShotOrigin(kind:.window,app:"SecretApp",captured:Date(),edited:true)
        let row = try model.store(png,source:nil,name:info.filename,origin:info,allowAutomatic:false)
        try ShotStorage(root:root.appendingPathComponent("studio")).saveLayers(original:ShotRaster.png(base),result:png,marks:[cover],to:.library)
        return Fixture(vault:vault,model:model,root:root,row:row,png:png)
    }
    private func done(_ vault:VaultSync) async throws {
        for _ in 0..<240 {
            if !vault.busy { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertFalse(vault.busy)
    }
    func testUploadContainsOnlyFinalImageAndPermittedMetadata() throws {
        let f = try fixture()
        let bytes = try f.row.verifiedImage()
        let payload = try VaultSync.payload(f.row,image:bytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with:payload) as? [String:String])
        XCTAssertEqual(Set(json.keys),Set(["digest","image","name","tags","ocr","note","baseModified","modifiedAt","collectedAt"]))
        XCTAssertEqual(Data(base64Encoded:json["image"] ?? ""),f.png)
        XCTAssertEqual(json["digest"],ShotRaster.digest(f.png))
        XCTAssertFalse(json.values.contains("SecretApp"))
        XCTAssertFalse(json.values.contains(f.row.file))
    }
    func testMissingFileIsSeparateAndMatchingFileRepairs() throws {
        let f = try fixture()
        let copy = f.root.appendingPathComponent("candidate.png")
        try FileManager.default.removeItem(atPath:f.row.file)
        XCTAssertFalse(f.row.readyForSync)
        XCTAssertEqual(f.vault.syncState(for:f.row),.missing)
        var outcome:Bool?
        f.vault.enqueue([f.row.id],model:f.model) { outcome = $0 }
        XCTAssertEqual(outcome,false)
        XCTAssertFalse(f.vault.busy)
        try Data([1,2,3]).write(to:copy)
        XCTAssertThrowsError(try f.model.repair(f.row.id,from:copy))
        XCTAssertFalse(f.row.originalAvailable)
        try f.png.write(to:copy)
        f.model.records[0].vaultError = "missing"
        try f.model.repair(f.row.id,from:copy)
        XCTAssertEqual(f.model.records.count,1)
        XCTAssertNil(f.model.records.first?.vaultError)
        XCTAssertEqual(try f.row.verifiedImage(),f.png)
        XCTAssertEqual(f.vault.syncState(for:f.model.records[0]),.local)
    }
    func testFailedImageAutomaticBackoffAndImmediateManualRetry() async throws {
        let f = try fixture(automatic:true)
        let digest = f.row.id
        var count = 0
        StubProtocol.handler = { request in
            guard request.httpMethod == "POST", request.url?.path == "/api/zhuazhua/captures",
                  request.value(forHTTPHeaderField:"Cookie") == "session=synthetic" else { throw URLError(.badURL) }
            count += 1
            if count == 1 { throw URLError(.notConnectedToInternet) }
            return (200,["ok":true,"storage":"cos","digest":digest,"modifiedAt":"2026-10-12T10:00:02.000Z"])
        }
        f.vault.enqueue([digest,digest],model:f.model,automaticRequest:true)
        try await done(f.vault)
        XCTAssertEqual(f.vault.syncState(for:f.model.records[0]),.retry)
        XCTAssertNil(f.model.records[0].vaultSyncedAt)
        XCTAssertEqual(try f.row.verifiedImage(),f.png)
        f.vault.enqueue([digest],model:f.model,automaticRequest:true)
        XCTAssertFalse(f.vault.busy)
        XCTAssertEqual(count,1)
        var results:[Bool] = []
        f.vault.enqueue([digest],model:f.model) { results.append($0) }
        f.vault.enqueue([digest],model:f.model) { results.append($0) }
        try await done(f.vault)
        XCTAssertEqual(results,[true,true])
        XCTAssertEqual(count,2)
        XCTAssertEqual(f.vault.syncState(for:f.model.records[0]),.synced)
        XCTAssertEqual(f.model.records[0].remoteStamp,"2026-10-12T10:00:02.000Z")
    }
    func testWebsiteVerificationCoalescesAndRejectsExpiredSession() async throws {
        let f = try fixture()
        var calls = 0
        StubProtocol.handler = { request in
            guard request.url?.path == "/api/zhuazhua/metrics" else { return (401,[:]) }
            calls += 1
            Thread.sleep(forTimeInterval:0.06)
            return (200,["days":7,"items":[]])
        }
        async let a = f.vault.connectWebsite()
        async let b = f.vault.connectWebsite()
        let results = await [a,b]
        XCTAssertEqual(results,[true,true])
        XCTAssertEqual(calls,1)
        XCTAssertTrue(f.vault.sessionConnected)
        let result = await f.vault.sync(f.row.id,model:f.model)
        XCTAssertFalse(result)
        XCTAssertFalse(f.vault.sessionConnected)
        XCTAssertNil(f.model.records[0].vaultSyncedAt)
        XCTAssertNotNil(f.model.records[0].vaultError)
    }
    func testOnlyCorrectServerReceiptTurnsGreen() async throws {
        let f = try fixture()
        let digest = f.row.id
        for receipt:[String:Any] in [["ok":true,"digest":digest,"storage":"local"],["ok":true,"digest":"wrong","storage":"cos"],["ok":false,"digest":digest,"storage":"cos"]] {
            StubProtocol.handler = { _ in (200,receipt) }
            let ok = await f.vault.sync(digest,model:f.model)
            XCTAssertFalse(ok)
            XCTAssertNil(f.model.records[0].vaultSyncedAt)
            XCTAssertEqual(f.vault.syncState(for:f.model.records[0]),.retry)
        }
    }
    func testPauseAndCorruptFilesNeverUpload() async throws {
        let f = try fixture()
        var count = 0
        StubProtocol.handler = { _ in count += 1; return (401,[:]) }
        f.vault.enqueue([f.row.id],model:f.model,automaticRequest:true)
        XCTAssertFalse(f.vault.busy)
        try Data("different".utf8).write(to:URL(fileURLWithPath:f.row.file))
        XCTAssertThrowsError(try f.row.verifiedImage())
        let ok = await f.vault.sync(f.row.id,model:f.model)
        XCTAssertFalse(ok)
        f.model.selectedFolder = "test"
        await f.model.save(f.row.id)
        XCTAssertEqual(f.model.records[0].state,"待重试")
        XCTAssertEqual(count,0)
    }
    func testLegacySavedPhotoAllowsNewPersonalMetadata() throws {
        let f = try fixture()
        f.model.records[0].state = "已保存"
        f.model.records[0].vaultSyncedAt = Date()
        f.model.records[0].noteDigest = "legacy"
        XCTAssertTrue(f.model.edit(f.row.id,note:"新备注",tags:"标注"))
        let edited = try XCTUnwrap(f.model.records.first)
        XCTAssertEqual(edited.note,"新备注")
        XCTAssertTrue(edited.readyForSync)
        XCTAssertEqual(edited.state,"已保存")
        XCTAssertEqual(edited.noteDigest,"legacy")
        XCTAssertEqual(try edited.verifiedImage(),f.png)
    }
    func testRetryScheduleHasCeilingAndResets() {
        let start = Date(timeIntervalSince1970:0)
        var schedule = ImageRetrySchedule()
        schedule.failed("a",now:start)
        XCTAssertTrue(schedule.ready("b",now:start))
        XCTAssertFalse(schedule.ready("a",now:start.addingTimeInterval(11)))
        XCTAssertTrue(schedule.ready("a",now:start.addingTimeInterval(12)))
        for _ in 1...20 { schedule.failed("a",now:start) }
        XCTAssertFalse(schedule.ready("a",now:start.addingTimeInterval(299)))
        XCTAssertTrue(schedule.ready("a",now:start.addingTimeInterval(300)))
        schedule.clear("a")
        XCTAssertTrue(schedule.ready("a",now:start))
    }
    private func remote(_ digest:String,note:String = "云端备注",stamp:String = "2026-11-01T12:00:00.020Z") -> RemoteLibrary.Picture {
        .init(digest:digest,name:"归档截图.png",note:note,tags:"演示",ocr:"TEST",collectedAt:"2026-11-01T11:15:23Z",modifiedAt:stamp,mime:"image/png")
    }
    func testTwoLibrariesRestoreOnlyCompositeAndRespectLocalEdit() async throws {
        let a = try fixture()
        let b = a.root.appendingPathComponent("machine-B")
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:b,preferences:prefs,cookies:{ [] })
        let remote1 = remote(a.row.id)
        let attachment = b.appendingPathComponent("note-attachments/image.png")
        let conflicts = try await PictureTransfer.receive(remote1,model:model,directory:b,attachment:attachment,busy:{ false }) {
            try a.row.verifiedImage()
        }
        XCTAssertEqual(conflicts,0)
        let saved = try XCTUnwrap(model.records.first)
        XCTAssertNil(saved.shotOrigin)
        XCTAssertEqual(saved.note,remote1.note)
        XCTAssertEqual(saved.ocrText,remote1.ocr)
        XCTAssertNotNil(saved.vaultSyncedAt)
        XCTAssertEqual(try Data(contentsOf:attachment),a.png)
        XCTAssertEqual(try saved.verifiedImage(),a.png)
        XCTAssertFalse(saved.source == a.row.source)
        XCTAssertNil(ShotStorage(root:b.appendingPathComponent("studio")).reopen(a.png,destination:.library))
        let same = try await PictureTransfer.receive(remote1,model:model,directory:b,attachment:nil,busy:{ false }) {
            XCTFail("unnecessary second download"); return a.png
        }
        XCTAssertEqual(same,0)
        XCTAssertEqual(model.records.count,1)
        let remote2 = remote(a.row.id,note:"另一台机器",stamp:"2026-11-01T12:00:02Z")
        _ = try await PictureTransfer.receive(remote2,model:model,directory:b,attachment:nil,busy:{ false }) { XCTFail(); return a.png }
        XCTAssertEqual(model.records.first?.note,remote2.note)
        XCTAssertTrue(model.edit(a.row.id,note:"暂未同步的本机备注",tags:"演示"))
        let newer = remote(a.row.id,note:"云端也更新",stamp:"2026-11-01T12:00:05Z")
        let conflict = try await PictureTransfer.receive(newer,model:model,directory:b,attachment:nil,busy:{ false }) { XCTFail(); return a.png }
        XCTAssertEqual(conflict,1)
        let reopened = WebsiteCapture(storage:b,preferences:prefs,cookies:{ [] })
        XCTAssertEqual(reopened.records.first?.note,"暂未同步的本机备注")
        XCTAssertNil(reopened.records.first?.vaultSyncedAt)
    }
    func testBadDownloadAndOrphanNeverClaimSuccessfulRestore() async throws {
        let a = try fixture()
        let dir = a.root.appendingPathComponent("machine-C")
        let model = WebsiteCapture(storage:dir,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{ [] })
        let picture = remote(a.row.id)
        let target = dir.appendingPathComponent(a.row.id+".png")
        do {
            _ = try await PictureTransfer.receive(picture,model:model,directory:dir,attachment:nil,busy:{false}) { Data([1,2,3]) }
            XCTFail("corrupt download")
        } catch { XCTAssertTrue(model.records.isEmpty) }
        XCTAssertFalse(FileManager.default.fileExists(atPath:target.path))
        try Data([42]).write(to:target)
        do {
            _ = try await PictureTransfer.receive(picture,model:model,directory:dir,attachment:nil,busy:{false}) { XCTFail(); return a.png }
            XCTFail("orphan indexed")
        } catch { XCTAssertTrue(model.records.isEmpty) }
        XCTAssertEqual(try Data(contentsOf:target),Data([42]))
        try FileManager.default.removeItem(at:target)
        _ = try await PictureTransfer.receive(picture,model:model,directory:dir,attachment:nil,busy:{false}) { a.png }
        try FileManager.default.removeItem(at:target)
        model.records[0].vaultError = "missing"
        _ = try await PictureTransfer.receive(picture,model:model,directory:dir,attachment:nil,busy:{false}) { a.png }
        XCTAssertNil(model.records.first?.vaultError)
        XCTAssertEqual(try Data(contentsOf:target),a.png)
        XCTAssertEqual(model.records.count,1)
    }
}
