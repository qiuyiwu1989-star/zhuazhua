import AppKit
import Combine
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
        let auth = HTTPCookie(properties:[.domain:"qiuyiwu.com",.path:"/",.name:"qy_session",.value:"synthetic",.secure:"TRUE"])!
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
        StubProtocol.handler = { _ in (200,["days":7,"items":[]]) }
        let connected = await f.vault.connectWebsite()
        XCTAssertTrue(connected)
        f.vault.didVerifyLibrary()
        var count = 0
        StubProtocol.handler = { request in
            guard request.httpMethod == "POST", request.url?.path == "/api/zhuazhua/captures",
                  request.value(forHTTPHeaderField:"Cookie") == "qy_session=synthetic" else { throw URLError(.badURL) }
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
        let attachment = b.appendingPathComponent("note-attachments/" + a.row.id + ".png")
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

    func testLegacyFileAloneIsNotAVerifiedConnection() async throws {
        let f = try fixture()
        let token = f.root.appendingPathComponent("fake-token")
        try Data("old-device".utf8).write(to:token)
        XCTAssertTrue(f.vault.hasDeviceCredential)
        XCTAssertFalse(f.vault.connected)
        StubProtocol.handler = { _ in (403,[:]) }
        f.vault.checkConnection()
        for _ in 0..<100 {
            try await Task.sleep(for:.milliseconds(10))
            if !f.vault.connecting { break }
        }
        XCTAssertFalse(f.vault.connected)
        XCTAssertTrue(f.vault.connectionMessage.contains("失败"))
        XCTAssertTrue(FileManager.default.fileExists(atPath:token.path))
    }

    func testMissingOrInvalidStampNeverClearsLastKnownVersion() async throws {
        let f = try fixture()
        let id = f.row.id
        let last = "2026-11-01T12:00:00Z"
        f.model.records[0].remoteStamp = last
        for stamp in ["", "broken"] {
            StubProtocol.handler = { _ in
                var receipt:[String:Any] = ["ok":true,"storage":"cos","digest":id]
                if !stamp.isEmpty { receipt["modifiedAt"] = stamp }
                return (200,receipt)
            }
            let ok = await f.vault.sync(id,model:f.model)
            XCTAssertFalse(ok)
            XCTAssertNil(f.model.records[0].vaultSyncedAt)
            XCTAssertEqual(f.model.records[0].remoteStamp,last)
        }
    }

    func testLostUploadAckReconcilesIdenticalCloudCopy() async throws {
        let f = try fixture()
        let p = remote(f.row.id)
        f.model.records[0].name = p.name
        f.model.records[0].tags = p.tags
        f.model.records[0].note = p.note
        f.model.records[0].ocrText = p.ocr
        f.model.records[0].vaultError = "reply lost"
        let count = try await PictureTransfer.receive(p,model:f.model,directory:f.root,attachment:nil,busy:{false}) {
            XCTFail(); return f.png
        }
        XCTAssertEqual(count,0)
        XCTAssertTrue(f.model.records[0].vaultSyncedAt != nil)
        XCTAssertNil(f.model.records[0].vaultError)
        XCTAssertFalse(f.model.records[0].readyForSync)
        XCTAssertEqual(f.model.records[0].remoteStamp,p.modifiedAt)
    }

    func testConflictingImageIsHeldUntilExplicitChoiceAndIsUndoable() async throws {
        let f = try fixture(automatic:true)
        let other = remote(f.row.id,note:"云端")
        XCTAssertTrue(f.model.edit(f.row.id,note:"本机",tags:"研究"))
        let count = try await PictureTransfer.receive(other,model:f.model,directory:f.root,attachment:nil,busy:{false}) {
            XCTFail(); return f.png
        }
        XCTAssertEqual(count,1)
        let conflict = try XCTUnwrap(f.model.records.first)
        XCTAssertEqual(conflict.remoteConflict,other)
        XCTAssertEqual(f.vault.syncState(for:conflict),.conflict)
        XCTAssertFalse(conflict.readyForSync)
        f.vault.enqueue([conflict.id],model:f.model,automaticRequest:true)
        XCTAssertFalse(f.vault.busy)
        let reload = WebsiteCapture(storage:f.root,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{[]})
        XCTAssertEqual(reload.records.first?.remoteConflict,other)
        XCTAssertTrue(f.model.edit(conflict.id,note:"刚刚编辑",tags:"研究"))
        XCTAssertFalse(f.model.resolve(conflict,useCloud:true))
        let latest = try XCTUnwrap(f.model.records.first)
        XCTAssertTrue(f.model.resolve(latest,useCloud:true))
        XCTAssertEqual(f.model.records.first?.note,other.note)
        XCTAssertNotNil(f.model.records.first?.vaultSyncedAt)
        XCTAssertEqual(f.model.records.first?.previousMetadata?.note,latest.note)
        f.model.restorePrevious(f.model.records[0])
        XCTAssertEqual(f.model.records.first?.note,latest.note)
        XCTAssertTrue(f.model.records[0].readyForSync)
        XCTAssertEqual(f.model.records[0].remoteStamp,other.modifiedAt)
        let body = try VaultSync.payload(f.model.records[0],image:f.png)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with:body) as? [String:String])
        XCTAssertNil(json["previousMetadata"])
        XCTAssertNil(json["remoteConflict"])
        XCTAssertEqual(json["baseModified"],other.modifiedAt)
    }
    func testDeviceVerificationAndWebsiteAuthAreIndependent() async throws {
        let f = try fixture()
        let token = f.root.appendingPathComponent("fake-token")
        try Data("fixture-device".utf8).write(to:token)
        StubProtocol.handler = { req in
            if req.value(forHTTPHeaderField:"Authorization") == "Bearer fixture-device" ||
               req.value(forHTTPHeaderField:"Cookie") == "qy_session=synthetic" { return (200,["days":7,"items":[]]) }
            return (401,[:])
        }
        f.vault.checkConnection()
        for _ in 0..<100 where f.vault.connecting { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(f.vault.connected)
        XCTAssertFalse(f.vault.sessionConnected)
        XCTAssertFalse(f.vault.libraryVerified)
        let url = try XCTUnwrap(URL(string:"https://qiuyiwu.com/api/zhuazhua/library"))
        let before = try await f.vault.authorizedRequest(url,websiteOnly:true)
        XCTAssertNil(before.value(forHTTPHeaderField:"Authorization"))
        let success = await f.vault.connectWebsite()
        XCTAssertTrue(success)
        XCTAssertTrue(f.vault.sessionConnected)
        let session = try await f.vault.authorizedRequest(url)
        XCTAssertNil(session.value(forHTTPHeaderField:"Authorization"))
        XCTAssertEqual(session.value(forHTTPHeaderField:"Cookie"),"qy_session=synthetic")
        XCTAssertFalse(f.vault.libraryVerified)
        f.vault.didVerifyLibrary()
        XCTAssertTrue(f.vault.libraryVerified)
        f.vault.invalidateWebsite("expired")
        XCTAssertTrue(f.vault.needsLogin)
        XCTAssertFalse(f.vault.libraryVerified)
        XCTAssertTrue(f.vault.description(for:f.row).contains("登录"))
    }
    func testChangingAutoSyncWhilePreparingRequestDoesNotUpload() async throws {
        let f = try fixture(automatic:true)
        var count = 0
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        prefs.set(true,forKey:"vaultAutomatic")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        let session = URLSession(configuration:config)
        defer { session.invalidateAndCancel() }
        let cookie = HTTPCookie(properties:[.domain:"qiuyiwu.com",.path:"/",.name:"qy_session",.value:"synthetic"])!
        var inProgress = false
        let vault = VaultSync(preferences:prefs,session:session,deviceURL:f.root.appendingPathComponent("fake-device"),cookies:{
            inProgress = true
            try? await Task.sleep(for:.milliseconds(100))
            return [cookie]
        })
        StubProtocol.handler = { _ in (200,["days":7,"items":[]]) }
        let connected = await vault.connectWebsite()
        XCTAssertTrue(connected)
        vault.didVerifyLibrary()
        inProgress = false
        StubProtocol.handler = { _ in count += 1; return (500,[:]) }
        vault.enqueue([f.row.id],model:f.model,automaticRequest:true)
        for _ in 0..<100 where !inProgress { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(inProgress)
        vault.automatic = false
        try await done(vault)
        XCTAssertEqual(count,0)
        XCTAssertNil(f.model.records.first?.vaultError)
        XCTAssertNil(f.model.records.first?.vaultSyncedAt)
    }

    func testPictureDraftRebasesOnlyUntouchedFieldsAndFlagsOverlaps() throws {
        var row = try fixture().row
        row.note = "初稿"
        row.tags = "纸张"
        var draft = PictureDraft(row)
        XCTAssertFalse(draft.dirty)
        draft.note = "本机"
        XCTAssertTrue(draft.dirty)
        row.tags = "胶片"
        XCTAssertFalse(draft.stale(row))
        XCTAssertEqual(draft.rebased(row).tags,"胶片")
        XCTAssertEqual(draft.rebased(row).note,"本机")
        row.note = "另一台"
        XCTAssertTrue(draft.stale(row))
        let chosen = draft.rebased(row)
        XCTAssertFalse(chosen.stale(row))
        XCTAssertTrue(chosen.dirty)
        row.note = "本机"
        XCTAssertFalse(draft.stale(row))
        XCTAssertFalse(draft.rebased(row).dirty)
    }

    func testHistoryFiltersAndRecoveryLinksDoNotHideOtherRecords() throws {
        let f = try fixture()
        let states:[CaptureSyncState] = [.local,.queued,.syncing,.retry,.missing,.conflict,.synced]
        for state in states {
            let matching = CaptureFilter.allCases.filter { $0 != .all && $0.includes(state,workspaceRetry:false) }
            XCTAssertEqual(matching.count,1)
            XCTAssertTrue(CaptureFilter.all.includes(state,workspaceRetry:false))
        }
        f.model.recordSearch = "之前的搜索"
        f.model.showRecords(.missing,first:f.row.id)
        XCTAssertEqual(f.model.selection,f.row.id)
        XCTAssertEqual(f.model.page,0)
        XCTAssertEqual(f.model.recordFilter,.missing)
        XCTAssertEqual(f.model.recordSearch,"")
        XCTAssertEqual(f.model.records.count,1)
    }

    func testSearchOnlyMatchesExactContentAndChecksAgainBeforeRestore() throws {
        let f = try fixture()
        let fm = FileManager.default
        let folder = f.root.appendingPathComponent("backup")
        let nested = folder.appendingPathComponent("renamed")
        try fm.createDirectory(at:nested,withIntermediateDirectories:true)
        try fm.removeItem(atPath:f.row.file)
        try Data([1,2,3]).write(to:folder.appendingPathComponent(f.row.id + ".png"))
        let candidate = nested.appendingPathComponent("new name.jpg")
        try f.png.write(to:candidate)
        let result = try OriginalRecovery.scan(folder,wanted:[f.row.id])
        XCTAssertEqual(result.matches.count,1)
        let confirmed = try XCTUnwrap(result.matches[f.row.id])
        XCTAssertEqual(confirmed.lastPathComponent,candidate.lastPathComponent)
        XCTAssertFalse(f.row.originalAvailable)
        try Data([1]).write(to:candidate)
        XCTAssertThrowsError(try f.model.repair(f.row.id,from:confirmed))
        XCTAssertFalse(f.row.originalAvailable)
        try f.png.write(to:candidate)
        try f.model.repair(f.row.id,from:confirmed)
        XCTAssertEqual(try f.row.verifiedImage(),f.png)
        XCTAssertEqual(try Data(contentsOf:candidate),f.png)
        XCTAssertEqual(f.model.records.count,1)
    }

    func testBackupScanSkipsPrivateHiddenSymlinksAndHonorsLimit() throws {
        let f = try fixture()
        let fm = FileManager.default
        let folder = f.root.appendingPathComponent("backup")
        let hidden = folder.appendingPathComponent(".hidden")
        let personal = folder.appendingPathComponent("ShotStudio.noindex/Layers")
        for path in [hidden,personal] {
            try fm.createDirectory(at:path,withIntermediateDirectories:true)
            try f.png.write(to:path.appendingPathComponent("example.png"))
        }
        let alias = folder.appendingPathComponent("alias.png")
        try fm.createSymbolicLink(at:alias,withDestinationURL:URL(fileURLWithPath:f.row.file))
        XCTAssertThrowsError(try OriginalRecovery.scan(personal,wanted:[f.row.id]))
        XCTAssertTrue(try OriginalRecovery.scan(folder,wanted:[f.row.id]).matches.isEmpty)
        XCTAssertTrue(try OriginalRecovery.scan(folder,wanted:[f.row.id],maxEntries:0).limited)
        try fm.removeItem(atPath:f.row.file)
        XCTAssertThrowsError(try f.model.repair(f.row.id,from:personal.appendingPathComponent("example.png")))
        XCTAssertFalse(f.row.originalAvailable)
    }

    func testReadOnlyAuditDetectsChangesWithoutMovingAnything() async throws {
        let f = try fixture()
        let target = URL(fileURLWithPath:f.row.file)
        let backup = f.root.appendingPathComponent("backup.png")
        try f.png.write(to:backup)
        var previous = f.row
        previous.vaultSyncedAt = Date()
        f.model.records[0] = previous
        try f.model.persist()
        let saved = try Data(contentsOf:f.root.appendingPathComponent("captures.json"))
        XCTAssertEqual(OriginalAudit.inspect(previous,directory:f.root),.verified)
        XCTAssertEqual(f.vault.syncState(for:previous),.synced)
        let other = Data("unrelated".utf8)
        try other.write(to:target,options:.atomic)
        XCTAssertNil(OriginalAudit.cached(previous))
        f.model.checkOriginals()
        for _ in 0..<200 where f.model.auditProgress != nil { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertEqual(f.model.auditReport?.changed,1)
        XCTAssertEqual(f.model.auditReport?.verified,0)
        XCTAssertEqual(try Data(contentsOf:f.root.appendingPathComponent("captures.json")),saved)
        XCTAssertEqual(try Data(contentsOf:target),other)
        XCTAssertEqual(f.vault.syncState(for:previous),.missing)
        XCTAssertTrue(f.vault.description(for:previous).contains("不同"))
        XCTAssertThrowsError(try previous.verifiedImage())
        try f.model.repair(previous.id,from:backup)
        let row = try XCTUnwrap(f.model.records.first)
        XCTAssertFalse(row.file == previous.file)
        XCTAssertEqual(row.id,previous.id)
        XCTAssertEqual(try row.verifiedImage(),f.png)
        XCTAssertNil(f.model.auditReport)
        XCTAssertEqual(try Data(contentsOf:target),other)
        let reopened = WebsiteCapture(storage:f.root,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{ [] })
        XCTAssertEqual(reopened.records.first?.file,row.file)
        XCTAssertEqual(try reopened.records.first?.verifiedImage(),f.png)
    }

    func testAuditClassifiesMissingSymlinkAndChangesToVerifiedBytes() throws {
        let f = try fixture()
        let url = URL(fileURLWithPath:f.row.file)
        let backup = f.root.appendingPathComponent("safe.png")
        let fm = FileManager.default
        XCTAssertEqual(OriginalAudit.inspect(f.row,directory:f.root),.verified)
        try fm.moveItem(at:url,to:backup)
        XCTAssertEqual(try OriginalAudit.scan([f.row],directory:f.root).missing,1)
        try fm.createSymbolicLink(at:url,withDestinationURL:backup)
        XCTAssertEqual(try OriginalAudit.scan([f.row],directory:f.root).unreadable,1)
        XCTAssertFalse(f.row.originalAvailable)
        try f.model.repair(f.row.id,from:backup)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath:url.path),backup.path)
        XCTAssertEqual(try OriginalAudit.scan(f.model.records,directory:f.root).verified,1)
        XCTAssertEqual(try Data(contentsOf:backup),f.png)
    }

    func testRestoringAFileWithUnchangedMetadataRefreshesTheLibrary() async throws {
        let a = try fixture()
        let dir = a.root.appendingPathComponent("restored")
        let m = WebsiteCapture(storage:dir,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{ [] })
        let cloud = remote(a.row.id)
        _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:nil,busy:{false}) { a.png }
        let row = try XCTUnwrap(m.records.first)
        let target = URL(fileURLWithPath:row.file)
        let unchanged = await OriginalAudit.unchanged([cloud],local:m.records,directory:dir,attachments:[])
        XCTAssertEqual(unchanged,[row.id])
        let requiresAttachment = await OriginalAudit.unchanged([cloud],local:m.records,directory:dir,attachments:[row.id])
        XCTAssertTrue(requiresAttachment.isEmpty)
        try FileManager.default.removeItem(at:target)
        let missing = await OriginalAudit.unchanged([cloud],local:m.records,directory:dir,attachments:[])
        XCTAssertTrue(missing.isEmpty)
        var refreshed = false
        let observation = m.objectWillChange.sink { refreshed = true }
        defer { observation.cancel() }
        _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:nil,busy:{false}) { a.png }
        XCTAssertTrue(refreshed)
        XCTAssertEqual(try row.verifiedImage(),a.png)
        XCTAssertEqual(m.records.first,row)
        try Data("changed".utf8).write(to:target,options:.atomic)
        do {
            _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:nil,busy:{false}) {
                XCTFail("should not overwrite"); return a.png
            }
            XCTFail("different local bytes")
        } catch { XCTAssertFalse(row.originalAvailable) }
        XCTAssertEqual(try Data(contentsOf:target),Data("changed".utf8))
    }

    func testAttachmentCannotEscapeThroughSymlinkOrOtherDirectory() async throws {
        let a = try fixture()
        let dir = a.root.appendingPathComponent("safe")
        let m = WebsiteCapture(storage:dir,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{ [] })
        let outside = a.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at:outside,withIntermediateDirectories:true)
        let link = dir.appendingPathComponent("note-attachments")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:outside)
        for folder in [outside,link] {
            do {
                let dest = folder.appendingPathComponent(a.row.id+".png")
                _ = try await PictureTransfer.receive(remote(a.row.id),model:m,directory:dir,attachment:dest,busy:{false}) { a.png }
                XCTFail("attachment escaped")
            } catch { XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath:outside.path).isEmpty) }
        }
    }

    func testUnchangedCloudStillChecksDamagedNoteAttachmentAndKeepsOldBytes() async throws {
        let a = try fixture()
        defer { try? FileManager.default.removeItem(at:a.root) }
        let dir = a.root.appendingPathComponent("second")
        let m = WebsiteCapture(storage:dir,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{ [] })
        let cloud = remote(a.row.id)
        let folder = dir.appendingPathComponent("note-attachments")
        let dest = folder.appendingPathComponent(a.row.id + ".png")
        _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:dest,busy:{false}) { a.png }
        let ready = await OriginalAudit.unchanged([cloud],local:m.records,directory:dir,attachments:[a.row.id])
        XCTAssertEqual(ready,[a.row.id])
        let before = m.records
        for damaged in [Data(repeating:0,count:a.png.count),Data()] {
            try damaged.write(to:dest,options:.atomic)
            let stale = await OriginalAudit.unchanged([cloud],local:m.records,directory:dir,attachments:[a.row.id])
            XCTAssertTrue(stale.isEmpty)
            _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:dest,busy:{false}) {
                XCTFail("verified local original should avoid redownload"); return a.png
            }
            XCTAssertEqual(try Data(contentsOf:dest),a.png)
            let history = folder.appendingPathComponent("Recovered.noindex")
            let files = (try? FileManager.default.contentsOfDirectory(at:history,includingPropertiesForKeys:nil)) ?? []
            XCTAssertTrue(files.contains { (try? Data(contentsOf:$0)) == damaged })
            let after = await OriginalAudit.unchanged([cloud],local:m.records,directory:dir,attachments:[a.row.id])
            XCTAssertEqual(after,[a.row.id])
            XCTAssertEqual(m.records,before)
        }
    }

    func testExistingAttachmentMustBeManagedAndCannotFollowLinks() async throws {
        let a = try fixture()
        defer { try? FileManager.default.removeItem(at:a.root) }
        let dir = a.root.appendingPathComponent("second")
        let m = WebsiteCapture(storage:dir,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{ [] })
        let cloud = remote(a.row.id)
        let fm = FileManager.default
        let folder = dir.appendingPathComponent("note-attachments")
        let dest = folder.appendingPathComponent(a.row.id + ".png")
        let other = a.root.appendingPathComponent("other.png")
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        try a.png.write(to:other)
        _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:nil,busy:{false}) { a.png }
        for file in [dest,other,folder.appendingPathComponent("other.png")] {
            if file == dest { try fm.createSymbolicLink(at:dest,withDestinationURL:other) }
            do {
                _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:file,busy:{false}) { a.png }
                XCTFail("unexpected path should fail")
            } catch {}
            XCTAssertEqual(try Data(contentsOf:other),a.png)
        }
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath:dest.path),other.path)
        try fm.removeItem(at:dest)
        try fm.linkItem(at:other,to:dest)
        let hits = await OriginalAudit.unchanged([cloud],local:m.records,directory:dir,attachments:[a.row.id])
        XCTAssertTrue(hits.isEmpty)
        do {
            _ = try await PictureTransfer.receive(cloud,model:m,directory:dir,attachment:dest,busy:{false}) { a.png }
            XCTFail("unexpected link should fail")
        } catch {}
        XCTAssertEqual(try Data(contentsOf:other),a.png)
    }

    func testHomeNeverConfusesPastCheckWithLoginOrPendingWork() async throws {
        let f = try fixture(automatic:true)
        let last = Date()
        f.vault.lastChecked = last
        var row = f.row
        row.vaultSyncedAt = last
        var drafts = [TextNote(title:"草稿"),TextNote(title:"已删除",deletedAt:last,markdown:"内容")]
        func status(_ absent:Int = 0) -> HomeSyncStatus {
            HomeSyncStatus.current(vault:f.vault,photos:[row],notes:drafts,unreadable:false,missing:absent,sending:false)
        }
        XCTAssertEqual(status(),.unverified)
        StubProtocol.handler = { _ in (200,["days":7,"items":[]]) }
        let connected = await f.vault.connectWebsite()
        XCTAssertTrue(connected)
        XCTAssertEqual(status(),.unverified)
        f.vault.didVerifyLibrary()
        f.vault.lastChecked = last
        XCTAssertEqual(status(),.checked(last))
        f.vault.checkingLibrary = true
        XCTAssertEqual(status(),.checking)
        f.vault.checkingLibrary = false
        drafts.append(TextNote(markdown:"正文"))
        XCTAssertEqual(status(),.pending)
        drafts.removeLast()
        row.vaultSyncedAt = nil
        XCTAssertEqual(status(),.pending)
        row.vaultError = "offline"
        XCTAssertEqual(status(),.problem)
        f.vault.automatic = false
        XCTAssertEqual(status(),.paused)
        row.remoteConflict = remote(row.id)
        XCTAssertEqual(status(),.review(1))
        XCTAssertEqual(status(2),.missing(2))
        row.remoteConflict = nil
        f.vault.invalidateWebsite("登录已过期")
        XCTAssertEqual(status(),.login)
        XCTAssertEqual(HomeSyncStatus.current(vault:f.vault,photos:[],notes:[],unreadable:true,missing:1,sending:false),.records)
        XCTAssertTrue(HomeSyncStatus.review(2).attention)
        XCTAssertFalse(HomeSyncStatus.paused.attention)
    }
}
