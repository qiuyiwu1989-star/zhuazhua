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
        var sent = false
        NoteProtocol.onRequest = { Task { @MainActor in sent = true } }
        NoteProtocol.delay = 0.3
        defer { NoteProtocol.onRequest = nil; NoteProtocol.delay = 0 }
        let task = Task { await model.sync(n.id) }
        for _ in 0..<300 {
            if sent { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertTrue(sent)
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

    func testSecondEditorCannotReplaceNewerNotesOrTrashOnFailedSave() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let writer = Notes(directory:root,telemetryEnabled:false)
        var note = TextNote(title:"草稿",markdown:"one")
        writer.records = [note]
        XCTAssertTrue(writer.persist())
        let old = Notes(directory:root,telemetryEnabled:false)
        note.markdown = "two"
        writer.edit(note)
        old.setTrashed(note.id,trashed:true)
        XCTAssertNil(old.records.first?.deletedAt)
        XCTAssertFalse(old.persist())
        let newer = Notes(directory:root,telemetryEnabled:false)
        XCTAssertEqual(newer.records.first?.markdown,"two")
        XCTAssertNil(newer.records.first?.deletedAt)
    }
    func testDuplicatingTrashedNoteCreatesVisibleFreshDraft() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let model = Notes(directory:root,telemetryEnabled:false)
        let original = TextNote(title:"草稿",deletedAt:Date(),markdown:"one",version:4,syncedAt:Date())
        model.records = [original]; model.showingTrash = true
        model.duplicate(original)
        XCTAssertNil(model.records.first?.deletedAt)
        XCTAssertFalse(model.showingTrash)
        XCTAssertEqual(model.records.first?.version,0)
        XCTAssertNil(model.records.first?.syncedAt)
        XCTAssertEqual(model.records.last,original)
    }

    func testLocalSaveErrorCanExportWithoutOverwritingOtherEditors() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let notes = Notes(directory:root,telemetryEnabled:false)
        var note = TextNote(title:"保留文字",markdown:"之前")
        notes.records = [note]
        XCTAssertTrue(notes.persist())
        let ledger = root.appendingPathComponent("notes.json")
        let changed = Data("another-writer".utf8)
        try changed.write(to:ledger)
        note.markdown = "未能保存的新内容"
        notes.edit(note)
        XCTAssertTrue(notes.unsavedChanges)
        XCTAssertFalse(notes.syncReadable)
        XCTAssertThrowsError(try notes.exportDrafts(to:ledger))
        XCTAssertEqual(try Data(contentsOf:ledger),changed)
        let copy = root.appendingPathComponent("rescue.json")
        try notes.exportDrafts(to:copy)
        let restored = try JSONDecoder().decode([TextNote].self,from:Data(contentsOf:copy))
        XCTAssertEqual(restored.first?.markdown,note.markdown)
        XCTAssertEqual(restored.first?.id,note.id)
    }

    func testStaleNoteReceiptDoesNotReplaceLocalVersion() async throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let token = root.appendingPathComponent("token"); try Data("fake-test-token".utf8).write(to:token)
        let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [NoteProtocol.self]
        let notes = Notes(directory:root,credentialURL:token,session:URLSession(configuration:configuration),telemetryEnabled:false)
        let draft = TextNote(title:"草稿",markdown:"更新",version:3)
        notes.records = [draft]
        NoteProtocol.status = 200
        NoteProtocol.reply = ["ok":true,"note":["id":draft.id,"version":2,"title":draft.title,"notes":"","tags":"",
                                         "sourceURL":"","markdown":draft.markdown,"attachments":draft.attachments]]
        await notes.sync(draft.id)
        XCTAssertEqual(notes.records.first?.version,3)
        XCTAssertNil(notes.records.first?.syncedAt)
        XCTAssertNotNil(notes.records.first?.error)
    }

    func testCloudConflictHoldsUploadsAndKeepsBothNotesOnRequest() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let notes = Notes(directory:root,telemetryEnabled:false)
        let draft = TextNote(title:"记录",markdown:"本机正文",version:2,wantsSync:true)
        notes.records = [draft]
        let stamp = "2026-11-01T12:00:00Z"
        let other = RemoteLibrary.Memo(id:draft.id,title:draft.title,markdown:"云端正文",tags:"",sourceURL:"",
                                        collectedAt:stamp,modifiedAt:stamp,version:3,attachments:[])
        let library = RemoteLibrary(rows:[:],pictures:[],notes:[other])
        XCTAssertEqual(try notes.receive(library),1)
        let saved = try XCTUnwrap(notes.records.first)
        XCTAssertFalse(saved.wantsSync)
        XCTAssertEqual(saved.remoteConflict,other)
        notes.enqueue([draft.id])
        XCTAssertFalse(notes.busy)
        notes.edit(TextNote(id:saved.id,title:saved.title,markdown:"新内容",version:2,remoteConflict:other))
        XCTAssertFalse(notes.separateVersions(saved))
        XCTAssertTrue(notes.separateVersions(notes.records[0]))
        let after = Notes(directory:root,telemetryEnabled:false)
        XCTAssertEqual(after.records.count,2)
        XCTAssertEqual(after.records.last?.markdown,"云端正文")
        XCTAssertEqual(after.records.first?.markdown,"新内容")
        XCTAssertEqual(after.records.last?.id,saved.id)
        XCTAssertFalse(after.records[0].id == saved.id)
        XCTAssertNil(after.records.first?.remoteConflict)
        XCTAssertNotNil(after.records.last?.syncedAt)
        XCTAssertTrue(after.records[0].needsUpload)
    }

    func testLostNoteReceiptRecognizesMatchingCloudContentAndPreservesLocalTitlePreference() throws {
        let root = try temporary(); defer { try? FileManager.default.removeItem(at:root) }
        let notes = Notes(directory:root,telemetryEnabled:false)
        let draft = TextNote(title:"摘要",automaticTitle:true,markdown:"摘要",version:1,wantsSync:true,error:"offline")
        notes.records = [draft]
        let stamp = "2026-11-01T12:00:00Z"
        let other = RemoteLibrary.Memo(id:draft.id,title:draft.title,markdown:draft.markdown,tags:"",sourceURL:"",
                                        collectedAt:stamp,modifiedAt:stamp,version:2,attachments:[])
        XCTAssertEqual(try notes.receive(.init(rows:[:],pictures:[],notes:[other])),0)
        let saved = try XCTUnwrap(notes.records.first)
        XCTAssertEqual(saved.automaticTitle,true)
        XCTAssertEqual(saved.version,2)
        XCTAssertFalse(saved.needsUpload)
        XCTAssertNil(saved.remoteConflict)
        XCTAssertNil(saved.error)
    }

    func testReinsertingVerifiedImageRepairsDamagedAttachmentOnly() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at:root) }
        let notes = Notes(directory:root,telemetryEnabled:false)
        let first = TextNote(title:"原稿",markdown:"保留文字")
        let next = TextNote(title:"另一篇",markdown:"重复引用")
        notes.records = [first,next]
        let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:3,pixelsHigh:3,bitsPerSample:8,samplesPerPixel:3,hasAlpha:false,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
        let image = try XCTUnwrap(bitmap.representation(using:.jpeg,properties:[:]))
        notes.attachImageData(image,id:first.id)
        let before = notes.records[0]
        let digest = try XCTUnwrap(before.attachments.first)
        let url = notes.attachmentURL(digest)
        let damaged = Data("damaged".utf8)
        try damaged.write(to:url,options:.atomic)
        notes.attachImageData(image,id:next.id)
        XCTAssertEqual(notes.records[0],before)
        XCTAssertEqual(notes.records[1].attachments,[digest])
        XCTAssertEqual(try Data(contentsOf:url),image)
        let old = try FileManager.default.contentsOfDirectory(at:url.deletingLastPathComponent().appendingPathComponent("Recovered.noindex"),includingPropertiesForKeys:nil)
        XCTAssertEqual(old.count,1)
        XCTAssertEqual(try Data(contentsOf:XCTUnwrap(old.first)),damaged)
        XCTAssertThrowsError(try OriginalAudit.ensureAttachment(url,digest:String(repeating:"a",count:64),directory:root) { damaged })
        XCTAssertEqual(try Data(contentsOf:url),image)
    }
}
