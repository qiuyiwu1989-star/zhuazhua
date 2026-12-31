import XCTest
import AppKit
import CryptoKit
@testable import Tendedero

final class NoteProtocol: URLProtocol {
    static var observedPaths: [String] = []
    static var route: ((URLRequest) -> (Int, [String: Any]))?
    static var onRequest: (() -> Void)?
    static var delay = 0.0
    static var failure: URLError.Code?
    static var status = 200
    static var reply: [String: Any] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.observedPaths.append(request.url!.path)
        if let failure = Self.failure { client?.urlProtocol(self, didFailWithError: URLError(failure)); return }
        if let route = Self.route { let result = route(request); Self.status = result.0; Self.reply = result.1 }
        Self.onRequest?()
        if Self.delay > 0 { Thread.sleep(forTimeInterval: Self.delay) }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: Self.status, httpVersion: nil, headerFields: ["Content-Type":"application/json"])!, cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self, didLoad: (try? JSONSerialization.data(withJSONObject:Self.reply)) ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class NotesTests: XCTestCase {
    func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("zhua-notes-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return root
    }
    func testDraftPersistsMarkdownAndAttachmentsAfterRestart() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let model = Notes(directory:root,telemetryEnabled:false)
        var note = TextNote(); note.markdown = "# 标题\n\n中文 **正文**"; note.title = "草稿"
        model.records = [note]; XCTAssertTrue(model.persist())
        let digest = String(repeating:"a",count:64)
        note.markdown += "\n![图片](/api/zhuazhua/image/\(digest))"
        model.edit(note)
        let restored = Notes(directory:root,telemetryEnabled:false)
        XCTAssertEqual(restored.records[0].markdown,note.markdown)
        XCTAssertEqual(restored.records[0].attachments,[digest])
        XCTAssertNil(restored.records[0].syncedAt)
    }
    func testDraftImageStaysInSeparateLocalAttachmentStore() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let model = Notes(directory:root,telemetryEnabled:false)
        let note = TextNote(); model.records = [note]
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:2,pixelsHigh:2,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let data = bitmap.representation(using:.png,properties:[:])!
        model.attachImageData(data,id:note.id)
        XCTAssertEqual(model.records[0].attachments.count,1)
        XCTAssertFalse(model.records[0].wantsSync)
        let digest = model.records[0].attachments[0]
        XCTAssertTrue(FileManager.default.fileExists(atPath:root.appendingPathComponent("note-attachments/" + digest + ".png").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("captures.json").path))
    }
    func testCorruptNotesLedgerIsPreserved() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let file = root.appendingPathComponent("notes.json"); let corrupt = Data("broken ledger".utf8)
        try corrupt.write(to:file)
        let model = Notes(directory:root,telemetryEnabled:false); model.records = [TextNote()]
        XCTAssertFalse(model.persist()); XCTAssertEqual(try Data(contentsOf:file),corrupt)
    }
    func testConflictKeepsLocalDraftAndVersion() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let token = root.appendingPathComponent("token"); try Data("fake-test-token".utf8).write(to:token)
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [NoteProtocol.self]
        let model = Notes(directory:root,credentialURL:token,session:URLSession(configuration:configuration),telemetryEnabled:false)
        var n = TextNote(); n.markdown = "local unsent text"; n.version = 2; model.records = [n]
        NoteProtocol.status = 409; NoteProtocol.reply = ["code":"version_conflict", "current":["version":3]]
        await model.sync(n.id)
        XCTAssertEqual(model.records[0].markdown,n.markdown)
        XCTAssertEqual(model.records[0].version,2)
        XCTAssertNotNil(model.records[0].error); XCTAssertNil(model.records[0].syncedAt)
        XCTAssertEqual(Notes(directory:root,telemetryEnabled:false).records[0].markdown,n.markdown)
    }
    func testSuccessfulSyncAdvancesVersionOnlyAfterAck() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let token = root.appendingPathComponent("token"); try Data("fake-test-token".utf8).write(to:token)
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [NoteProtocol.self]
        let model = Notes(directory:root,credentialURL:token,session:URLSession(configuration:configuration),telemetryEnabled:false)
        var n = TextNote(); n.markdown = "**note**"; model.records = [n]
        NoteProtocol.status = 200; NoteProtocol.reply = ["ok":true,"note":["id":n.id,"version":1,"markdown":n.markdown,"title":n.title,"tags":n.tags,"sourceURL":n.sourceURL,"attachments":n.attachments]]
        await model.sync(n.id)
        XCTAssertEqual(model.records[0].version,1); XCTAssertNotNil(model.records[0].syncedAt)
    }
    func testAttachmentReferencesDeduplicateAndRejectOtherPaths() {
        let digest = String(repeating:"b",count:64)
        let image = "![图](/api/zhuazhua/image/\(digest))"
        XCTAssertEqual(Notes.attachmentDigests(image + image),[digest])
        XCTAssertEqual(Notes.attachmentDigests("[不是图片](/api/zhuazhua/image/\(digest)) ![bad](file:///private/data)"),[])
    }
    func testBasicMarkdownBlocksKeepCodeLiteral() {
        let blocks = NoteBlock.parse("# Heading\n- item\n1. ordered\n> quote\n```swift\n<script>never run</script>\n```\n---")
        XCTAssertEqual(blocks.map(\.kind), [.heading(1), .list("•"), .list("1."), .quote, .code, .rule])
        XCTAssertEqual(blocks[4].text, "<script>never run</script>")
    }
    func testFieldLimitsAndDraftSubmissionFlag() {
        var n = TextNote(); n.title = String(repeating:"a",count:513)
        XCTAssertNotNil(Notes.validationError(n)); n.title = "valid"
        XCTAssertNil(Notes.validationError(n)); XCTAssertFalse(n.wantsSync)
    }
    func testWrongAckDoesNotMarkSynced() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let token = root.appendingPathComponent("token"); try Data("fake-test-token".utf8).write(to:token)
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [NoteProtocol.self]
        let model = Notes(directory:root,credentialURL:token,session:URLSession(configuration:configuration),telemetryEnabled:false)
        var n = TextNote(); n.markdown = "note"; model.records = [n]
        NoteProtocol.status = 200; NoteProtocol.reply = ["ok":true,"note":["id":UUID().uuidString,"version":1]]
        await model.sync(n.id)
        XCTAssertNil(model.records[0].syncedAt); XCTAssertEqual(model.records[0].version,0)
    }
    func testJPEGAttachmentPreservesOriginalBytes() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let model = Notes(directory:root,telemetryEnabled:false)
        let note = TextNote(); model.records = [note]
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:2,pixelsHigh:2,bitsPerSample:8,samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let input = bitmap.representation(using:.jpeg,properties:[:])!
        model.attachImageData(input,id:note.id)
        let digest = try XCTUnwrap(model.records[0].attachments.first)
        XCTAssertEqual(digest, SHA256.hash(data:input).map { String(format:"%02x",$0) }.joined())
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("note-attachments/"+digest+".png")),input)
    }
    func testMismatchedContentAckCannotMarkSynced() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let token = root.appendingPathComponent("token"); try Data("test".utf8).write(to:token)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NoteProtocol.self]
        let model = Notes(directory:root,credentialURL:token,session:URLSession(configuration:config),telemetryEnabled:false)
        var n = TextNote(); n.markdown = "must survive"; model.records = [n]
        NoteProtocol.status = 200; NoteProtocol.reply = ["ok":true,"note":["id":n.id,"version":1,"markdown":"WRONG"]]
        await model.sync(n.id)
        XCTAssertNil(model.records[0].syncedAt)
        XCTAssertEqual(model.records[0].version,0)
    }
    func testNetworkFailureSurvivesFreshInstance() async throws {
        for failure in [URLError.Code.notConnectedToInternet, .timedOut, .networkConnectionLost] {
            let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
            let token = root.appendingPathComponent("token"); try Data("test".utf8).write(to:token)
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NoteProtocol.self]
            let model = Notes(directory:root,credentialURL:token,session:URLSession(configuration:config),telemetryEnabled:false)
            var n = TextNote(); n.title = "Reliability test"; n.markdown = "source bytes"; n.sourceURL = "https://example.org/reliability"; n.wantsSync = true; model.records = [n]
            NoteProtocol.failure = failure
            await model.sync(n.id)
            NoteProtocol.failure = nil
            let restored = Notes(directory:root,telemetryEnabled:false).records[0]
            XCTAssertEqual(restored.markdown,n.markdown); XCTAssertEqual(restored.sourceURL,n.sourceURL)
            XCTAssertTrue(restored.wantsSync); XCTAssertNil(restored.syncedAt); XCTAssertNotNil(restored.error)
        }
    }
    func testEditDuringUploadIsNotMarkedSynced() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let token = root.appendingPathComponent("token"); try Data("test".utf8).write(to:token)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NoteProtocol.self]
        let model = Notes(directory:root,credentialURL:token,session:URLSession(configuration:config),telemetryEnabled:false)
        var n = TextNote(); n.title = "audit"; n.markdown = "old content"; model.records = [n]
        NoteProtocol.status = 200; NoteProtocol.reply = ["ok":true,"note":["id":n.id,"version":1,"markdown":n.markdown,"title":n.title,"tags":n.tags,"sourceURL":n.sourceURL,"attachments":n.attachments]]
        let started = expectation(description:"request sent")
        NoteProtocol.onRequest = { started.fulfill() }; NoteProtocol.delay = 0.2
        defer { NoteProtocol.onRequest = nil; NoteProtocol.delay = 0 }
        let task = Task { await model.sync(n.id) }
        await fulfillment(of:[started],timeout:3)
        n.markdown = "new content"; model.edit(n)
        await task.value
        let restored = Notes(directory:root,telemetryEnabled:false).records[0]
        XCTAssertEqual(restored.markdown,"new content"); XCTAssertNil(restored.syncedAt)
        XCTAssertEqual(restored.version,1)
    }
    func testLocalWriteFailureNeverReportsSaved() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let model = Notes(directory:root,telemetryEnabled:false)
        var n = TextNote(); n.markdown = "old"; n.title = "audit"; model.records = [n]
        XCTAssertTrue(model.persist())
        // Replace only disposable test ledger with a directory to force atomic write failure.
        try FileManager.default.removeItem(at:root.appendingPathComponent("notes.json"))
        try FileManager.default.createDirectory(at:root.appendingPathComponent("notes.json"),withIntermediateDirectories:false)
        n.markdown = "unsaved"; model.edit(n)
        XCTAssertTrue(model.message.hasPrefix("本地保存失败"))
        XCTAssertNil(model.records[0].syncedAt)
    }
    func testAttachmentInterruptionThenRestartAndRetry() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let token = root.appendingPathComponent("token"); try Data("isolated-test-token".utf8).write(to:token)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [NoteProtocol.self]
        let session = URLSession(configuration:config)
        let model = Notes(directory:root,credentialURL:token,session:session,telemetryEnabled:false)
        var n = TextNote(); n.title = "attachment audit"; n.markdown = "original body"; n.sourceURL = "https://example.org/audit"; model.records = [n]
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:2,pixelsHigh:2,bitsPerSample:8,samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let original = bitmap.representation(using:.png,properties:[:])!
        model.attachImageData(original,id:n.id)
        model.records[0].wantsSync = true
        let snapshot = model.records[0]
        NoteProtocol.observedPaths = []
        NoteProtocol.failure = .networkConnectionLost
        defer { NoteProtocol.failure = nil; NoteProtocol.route = nil }
        await model.sync(n.id)
        XCTAssertEqual(NoteProtocol.observedPaths,["/api/zhuazhua/captures"])
        XCTAssertNil(model.records[0].syncedAt)
        let restored = Notes(directory:root,credentialURL:token,session:session,telemetryEnabled:false)
        XCTAssertEqual(restored.records[0].markdown,snapshot.markdown)
        XCTAssertTrue(restored.records[0].wantsSync)
        let digest = try XCTUnwrap(snapshot.attachments.first)
        XCTAssertEqual(try Data(contentsOf:root.appendingPathComponent("note-attachments/"+digest+".png")), original)
        NoteProtocol.failure = nil
        var paths: [String] = []
        NoteProtocol.route = { request in
            paths.append(request.url!.path)
            if request.url!.path.hasSuffix("captures") { return (200,["ok":true,"digest":digest,"storage":"cos"]) }
            return (200,["ok":true,"note":["id":snapshot.id,"version":1,"title":snapshot.title,"markdown":snapshot.markdown,"sourceURL":snapshot.sourceURL,"tags":snapshot.tags,"attachments":snapshot.attachments]])
        }
        await restored.sync(n.id)
        XCTAssertEqual(paths,["/api/zhuazhua/captures","/api/zhuazhua/notes"])
        let final = Notes(directory:root,telemetryEnabled:false).records[0]
        XCTAssertNotNil(final.syncedAt); XCTAssertEqual(final.version,1)
        XCTAssertEqual(final.markdown,snapshot.markdown)
    }
    func testPreviewCannotOpenJavascriptLinks() {
        let rendered = MarkdownNotePreview.inline("[link](javascript:alert) <script>hello</script>")
        XCTAssertTrue(rendered.runs.allSatisfy { $0.link == nil })
    }
}
