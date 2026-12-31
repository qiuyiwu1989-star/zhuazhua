import XCTest
import Foundation
import AppKit
@testable import Tendedero

final class StubProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, [String: Any]))!
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, json) = try Self.handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: json))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
@MainActor
final class CaptureTests: XCTestCase {
    private func imageData() throws -> Data {
        let ctx = try XCTUnwrap(ShotDrawing.context(width:12,height:12))
        ctx.setFillColor(CGColor(srgbRed:0.2,green:0.7,blue:0.2,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:12,height:12))
        return try ShotRaster.png(XCTUnwrap(ctx.makeImage()))
    }
    private func fixture() throws -> (WebsiteCapture, URL, UserDefaults) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [StubProtocol.self]
        let model = WebsiteCapture(storage: root, preferences: defaults,
                                   session: URLSession(configuration: config), cookies: { [] })
        return (model, root, defaults)
    }
    func testLocalCopySurvivesSourceRemovalAndRestart() throws {
        let (model, root, defaults) = try fixture()
        let source = root.appendingPathComponent("input.png")
        try imageData().write(to: source)
        let id = try XCTUnwrap(model.stage(source))
        XCTAssertEqual(model.stage(source), id)
        XCTAssertEqual(model.records.count, 1)
        try FileManager.default.removeItem(at: source)
        let restored = WebsiteCapture(storage: root, preferences: defaults, cookies: { [] })
        XCTAssertEqual(restored.records.first?.id, id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: restored.records[0].file))
    }
    func testPlacementFailureRetryDoesNotReupload() async throws {
        let (model, root, _) = try fixture()
        let source = root.appendingPathComponent("input.png")
        try imageData().write(to: source)
        let id = try XCTUnwrap(model.stage(source))
        model.selectedFolder = "f-test"
        var uploads = 0; var placements = 0
        StubProtocol.handler = { request in
            if request.url!.path.hasSuffix("/upload") {
                uploads += 1
                return (200, ["ok": true, "files": [["ok": true, "digest": id]]])
            }
            placements += 1
            return placements == 1 ? (500, ["error": "failed"]) : (200, ["ok": true, "moved": 1])
        }
        await model.save(id)
        XCTAssertEqual(model.records[0].state, "待重试")
        XCTAssertNotNil(model.records[0].digest)
        await model.save(id)
        XCTAssertEqual(model.records[0].state, "已保存")
        XCTAssertEqual(uploads, 1)
        XCTAssertEqual(placements, 2)
    }
    func testExpiredLoginAndPerFileFailureStayRetryable() async throws {
        let (model, root, _) = try fixture()
        let source = root.appendingPathComponent("input.png")
        try imageData().write(to: source)
        let id = try XCTUnwrap(model.stage(source)); model.selectedFolder = "f-test"
        StubProtocol.handler = { _ in (302, [:]) }
        await model.save(id)
        XCTAssertEqual(model.records[0].state, "待重试")
        XCTAssertNil(model.records[0].digest)
        StubProtocol.handler = { _ in (200, ["ok": true, "files": [["ok": false, "error": "quota"]]]) }
        await model.save(id)
        XCTAssertEqual(model.records[0].state, "待重试")
        XCTAssertNil(model.records[0].digest)
    }
    func testNotesAreUploadedAndPlacedTogether() async throws {
        let (model, root, _) = try fixture()
        let source = root.appendingPathComponent("input.png")
        try imageData().write(to: source)
        let id = try XCTUnwrap(model.stage(source)); model.selectedFolder = "f-test"
        model.edit(id, note: "我的备注", tags: "课程")
        let stamp = ISO8601DateFormatter().string(from:model.records[0].created)
        let md = "# 桌面采集备注\n\n图片标识：\(id)\n\n采集时间：\(stamp)\n\n标签：课程\n\n我的备注\n"
        let noteID = ShotRaster.digest(Data(md.utf8))
        var uploads = 0
        StubProtocol.handler = { req in
            if req.url!.path.hasSuffix("/upload") {
                uploads += 1
                return (200, ["ok": true, "files": [["ok": true, "digest": uploads == 1 ? id : noteID]]])
            }
            return (200, ["ok": true, "moved": 2])
        }
        await model.save(id)
        XCTAssertEqual(uploads, 2)
        XCTAssertEqual(model.records[0].state, "已保存")
        XCTAssertNotNil(model.records[0].noteDigest)
    }
    func testWorkspaceFailureStaysSeparateAndMissingOriginalIsNotRetried() async throws {
        let (model, _, _) = try fixture()
        let row = try model.store(imageData(),source:nil,name:"fixture",origin:nil,allowAutomatic:false)
        model.records[0].vaultSyncedAt = Date()
        model.selectedFolder = "archive"
        model.records[0].folder = "archive"
        model.records[0].folderName = "archive"
        XCTAssertEqual(model.workspaceName(for:model.records[0]),"已选工作区")
        model.folders = [CaptureFolder(id:"archive",name:"原工作区")]
        model.selectedFolder = "different"
        XCTAssertEqual(model.workspaceName(for:model.records[0]),"原工作区")
        var requests = 0
        StubProtocol.handler = { _ in requests += 1; return (401,[:]) }
        await model.save(row.id)
        XCTAssertEqual(model.workspaceRetries.map(\.id),[row.id])
        XCTAssertEqual(model.records[0].folderName,"原工作区")
        XCTAssertFalse(model.records[0].requiresSync)
        try FileManager.default.removeItem(atPath:row.file)
        XCTAssertTrue(model.workspaceRetries.isEmpty)
        XCTAssertEqual(model.records[0].workspaceStatus,"需先找回原图")
        await model.save(row.id)
        XCTAssertEqual(requests,1)
        XCTAssertEqual(model.records[0].state,"待重试")
        XCTAssertEqual(model.records[0].folder,"archive")
    }

    func testWorkspaceRejectsMismatchedImageReceiptAndRecovers() async throws {
        let (model, _, _) = try fixture()
        let row = try model.store(imageData(),source:nil,name:"fixture",origin:nil,allowAutomatic:false)
        model.selectedFolder = "archive"
        var uploads = 0, placements = 0
        let wrong = String(repeating:"b",count:64)
        model.records[0].digest = wrong
        StubProtocol.handler = { request in
            if request.url!.path.hasSuffix("/upload") {
                uploads += 1
                return (200,["ok":true,"files":[["ok":true,"digest": uploads == 1 ? wrong : row.id]]])
            }
            placements += 1
            return (200,["ok":true,"moved":1])
        }
        await model.save(row.id)
        XCTAssertEqual(model.records[0].state,"待重试")
        XCTAssertEqual(placements,0)
        XCTAssertTrue(model.records[0].error?.contains("不符") == true)
        await model.save(row.id)
        XCTAssertEqual(uploads,2)
        XCTAssertEqual(placements,1)
        XCTAssertEqual(model.records[0].digest,row.id)
        XCTAssertEqual(model.records[0].state,"已保存")
        XCTAssertTrue(model.workspaceRetries.isEmpty)
    }

    func testWorkspaceMismatchedNoteReceiptDoesNotPlaceWrongAttachment() async throws {
        let (model, _, _) = try fixture()
        let row = try model.store(imageData(),source:nil,name:"fixture",origin:nil,allowAutomatic:false)
        model.selectedFolder = "archive"
        model.edit(row.id,note:"updated",tags:"")
        model.records[0].noteDigest = String(repeating:"b",count:64)
        var uploads = 0, placements = 0
        StubProtocol.handler = { request in
            if request.url!.path.hasSuffix("/upload") {
                uploads += 1
                return (200,["ok":true,"files":[["ok":true,"digest":row.id]]])
            }
            placements += 1
            return (200,["ok":true,"moved":2])
        }
        await model.save(row.id)
        XCTAssertEqual(uploads,2)
        XCTAssertEqual(placements,0)
        XCTAssertEqual(model.records[0].state,"待重试")
        XCTAssertEqual(model.records[0].digest,row.id)
    }
    func testCorruptLedgerIsNotOverwritten() throws {
        let (_, root, defaults) = try fixture()
        let ledger = root.appendingPathComponent("captures.json")
        let broken = Data("broken".utf8); try broken.write(to: ledger)
        let model = WebsiteCapture(storage: root, preferences: defaults, cookies: { [] })
        let source = root.appendingPathComponent("input.png"); try imageData().write(to: source)
        XCTAssertNil(model.stage(source))
        XCTAssertEqual(try Data(contentsOf: ledger), broken)
    }

    func testMovedLibraryResolvesOnlyMatchingLocalOriginal() throws {
        let (model,root,defaults) = try fixture()
        let png = try imageData()
        let row = try model.store(png,source:nil,name:"moved.png",origin:nil,allowAutomatic:false)
        let moved = root.appendingPathComponent("other-computer")
        try FileManager.default.createDirectory(at:moved,withIntermediateDirectories:true)
        for name in ["captures.json",URL(fileURLWithPath:row.file).lastPathComponent] {
            try FileManager.default.copyItem(at:root.appendingPathComponent(name),to:moved.appendingPathComponent(name))
        }
        // A backup may still be mounted at the old path.
        let restored = WebsiteCapture(storage:moved,preferences:defaults,cookies:{[]})
        let migrated = try XCTUnwrap(restored.records.first)
        XCTAssertEqual(URL(fileURLWithPath:migrated.file).deletingLastPathComponent().path,moved.path)
        XCTAssertEqual(migrated.file,migrated.source)
        XCTAssertTrue(migrated.originalAvailable)
        XCTAssertEqual(try migrated.verifiedImage(),png)
        try Data([13,37]).write(to:moved.appendingPathComponent(row.id+".png"))
        let wrong = WebsiteCapture(storage:moved,preferences:defaults,cookies:{[]})
        XCTAssertFalse(try XCTUnwrap(wrong.records.first).originalAvailable)
        XCTAssertFalse(wrong.records[0].readyForSync)
        XCTAssertEqual(try row.verifiedImage(),png)
    }
    func testOtherWriterAndCorruptLedgerCannotBeClobbered() throws {
        let (first,root,defaults) = try fixture()
        let second = WebsiteCapture(storage:root,preferences:defaults,cookies:{[]})
        let row = try first.store(imageData(),source:nil,name:"kept.png",origin:nil,allowAutomatic:false)
        let ledger = root.appendingPathComponent("captures.json")
        let expected = try Data(contentsOf:ledger)
        XCTAssertThrowsError(try second.persist())
        XCTAssertEqual(try Data(contentsOf:ledger),expected)
        let damaged = Data("partial external update".utf8)
        try damaged.write(to:ledger)
        XCTAssertFalse(first.edit(row.id,note:"change",tags:""))
        XCTAssertEqual(first.records.first?.note,"")
        XCTAssertEqual(try Data(contentsOf:ledger),damaged)
    }
    func testDuplicateRestoresFileAndClearsStaleError() throws {
        let (model,root,defaults) = try fixture()
        let png = try imageData()
        let row = try model.store(png,source:nil,name:"restore.png",origin:nil,allowAutomatic:false)
        model.records[0].vaultSyncedAt = Date()
        model.records[0].vaultError = "missing"
        try model.persist()
        try FileManager.default.removeItem(atPath:row.file)
        let copy = root.appendingPathComponent("new.png")
        try png.write(to:copy)
        XCTAssertEqual(model.stage(copy,allowAutomatic:false),row.id)
        let other = WebsiteCapture(storage:root,preferences:defaults,cookies:{[]})
        XCTAssertNil(other.records.first?.vaultError)
        XCTAssertFalse(other.records[0].requiresSync)
        XCTAssertEqual(try other.records[0].verifiedImage(),png)
    }
}
