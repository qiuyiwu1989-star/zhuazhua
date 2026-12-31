import AppKit
import XCTest
@testable import Tendedero

@MainActor final class LibraryBackupTests:XCTestCase {
    private struct Sample {
        let root:URL
        let library:URL
        let image:CaptureRecord
        let snapshot:LibraryBackup.Snapshot
        let attachment:Data
    }
    private func sample(omit:Bool = false) throws -> Sample {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = root.appendingPathComponent("source")
        let pref = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:library,preferences:pref,cookies:{[]})
        let notes = Notes(directory:library,telemetryEnabled:false)
        let quotes = HighlightLibrary(folder:library.appendingPathComponent("Highlights"),home:root)
        let topics = ResearchTopics(directory:library)
        addTeardownBlock { try? FileManager.default.removeItem(at:root) }
        let ctx = try XCTUnwrap(ShotDrawing.context(width:112,height:60))
        ctx.setFillColor(CGColor(red:0.4,green:0.7,blue:0.3,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:112,height:60))
        let png = try ShotRaster.png(XCTUnwrap(ctx.makeImage()))
        let origin = ShotOrigin(kind:.area,app:"LocalAppName",captured:Date())
        let image = try model.store(png,source:root.appendingPathComponent("never-share-a-source.jpg"),
                                    name:"截图.png",origin:origin,allowAutomatic:false)
        XCTAssertTrue(model.edit(image.id,note:"检验图片备注",tags:"测试"))
        XCTAssertTrue(notes.create("文稿",title:"备份演练"))
        let nid = try XCTUnwrap(notes.selected)
        ctx.setFillColor(CGColor(red:0,green:0.2,blue:0.8,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:112,height:60))
        let attachment = try ShotRaster.png(XCTUnwrap(ctx.makeImage()))
        notes.attachImageData(attachment,id:nid)
        XCTAssertEqual(notes.records.first?.attachments,[ShotRaster.digest(attachment)])
        let quote = try quotes.add("这是一条划线",source:"演练",resolve:false).0
        XCTAssertNotNil(topics.create("测试主题",including:["picture:"+image.id,"quote:"+quote.id,"note:"+nid]))
        XCTAssertTrue(topics.toggleFavorite("picture:"+image.id))
        try ShotStorage.create(Data("private-fixture".utf8),at:library.appendingPathComponent(".vault-device-token"))
        let studio = ShotStorage(root:library.appendingPathComponent("ShotStudio.noindex"))
        _ = try studio.savePrivate(attachment,origin:origin)
        try studio.prepare(studio.layers)
        try ShotStorage.create(Data("layer-data".utf8),at:studio.layers.appendingPathComponent("example.png"))
        if omit {
            try FileManager.default.removeItem(atPath:image.file)
            try Data("replaced".utf8).write(to:notes.attachmentURL(ShotRaster.digest(attachment)))
        }
        let snapshot = try LibraryBackup.Snapshot(images:model,notes:notes,quotes:quotes,topics:topics)
        return Sample(root:root,library:library,image:image,snapshot:snapshot,attachment:attachment)
    }

    func testBackupIsPortableAndPreservesEvidenceWithoutPrivateFiles() throws {
        let f = try sample()
        let result = try LibraryBackup.write(f.snapshot,in:f.root)
        let before = result.manifest
        XCTAssertEqual(before.summary.images,1)
        XCTAssertEqual(before.summary.notes,1)
        XCTAssertEqual(before.summary.attachments,1)
        XCTAssertEqual(before.summary.quotes,1)
        XCTAssertEqual(before.summary.topics,1)
        XCTAssertFalse(before.summary.incomplete)
        let file = result.dataFolder.appendingPathComponent("captures.json")
        let raw = try String(contentsOf:file,encoding:.utf8)
        XCTAssertFalse(raw.contains("never-share-a-source") || raw.contains("LocalAppName") || raw.contains(f.root.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:result.dataFolder.appendingPathComponent(".vault-device-token").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:result.dataFolder.appendingPathComponent("ShotStudio.noindex").path))
        XCTAssertEqual(try LibraryBackup.verify(result.folder).manifest,before)
        let dest = f.root.appendingPathComponent("restored")
        try FileManager.default.copyItem(at:result.dataFolder,to:dest)
        // Removing the original fixture makes any dependence on an old absolute path fail.
        try FileManager.default.removeItem(at:f.library)
        let photos = WebsiteCapture(storage:dest,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{[]})
        let notes = Notes(directory:dest,telemetryEnabled:false)
        let quotes = HighlightLibrary(folder:dest.appendingPathComponent("Highlights"),home:dest)
        quotes.reload(resolve:false)
        let topics = ResearchTopics(directory:dest)
        let image = try XCTUnwrap(photos.records.first)
        XCTAssertTrue(image.belongs(to:dest))
        XCTAssertEqual(try ShotRaster.digest(image.verifiedImage()),f.image.id)
        XCTAssertEqual(image.note,"检验图片备注")
        XCTAssertEqual(notes.records.first?.title,"备份演练")
        XCTAssertEqual(try Data(contentsOf:notes.attachmentURL(ShotRaster.digest(f.attachment))),f.attachment)
        XCTAssertEqual(quotes.items.first?.text,"这是一条划线")
        XCTAssertEqual(topics.topics.first?.name,"测试主题")
        XCTAssertEqual(topics.memberships.count,3)
        XCTAssertEqual(topics.favorites,["picture:"+image.id])
        XCTAssertEqual(try LibraryBackup.verify(result.folder).manifest,before)
    }

    func testMissingOrReplacedFileDoesNotDiscardTheCorrespondingRecord() throws {
        let f = try sample(omit:true)
        let copy = try LibraryBackup.write(f.snapshot,in:f.root)
        let report = try LibraryBackup.verify(copy.folder).manifest.summary
        XCTAssertTrue(report.incomplete)
        XCTAssertEqual(report.missingImages,[f.image.id])
        XCTAssertEqual(report.missingAttachments,[ShotRaster.digest(f.attachment)])
        XCTAssertTrue(report.text.contains("缺少 1 张原图"))
        XCTAssertEqual(report.notes,1)
        let rows = try JSONDecoder().decode([CaptureRecord].self,from:Data(contentsOf:copy.dataFolder.appendingPathComponent("captures.json")))
        XCTAssertEqual(rows.first?.id,f.image.id)
        XCTAssertEqual(rows.first?.note,"检验图片备注")
        XCTAssertFalse(FileManager.default.fileExists(atPath:copy.dataFolder.appendingPathComponent(rows[0].file).path))
    }

    func testVerificationRejectsExtraFilesReplacementSymlinksAndMissingImage() throws {
        let f = try sample()
        let copy = try LibraryBackup.write(f.snapshot,in:f.root)
        let extra = copy.dataFolder.appendingPathComponent(".vault-device-token")
        try Data("other".utf8).write(to:extra)
        XCTAssertThrowsError(try LibraryBackup.verify(copy.folder))
        try FileManager.default.removeItem(at:extra)
        let note = copy.dataFolder.appendingPathComponent("notes.json")
        let noteBytes = try Data(contentsOf:note)
        try Data("[]".utf8).write(to:note)
        XCTAssertThrowsError(try LibraryBackup.verify(copy.folder))
        try noteBytes.write(to:note)
        let original = URL(fileURLWithPath:f.image.file)
        let backup = copy.dataFolder.appendingPathComponent(original.lastPathComponent)
        try FileManager.default.removeItem(at:backup)
        XCTAssertThrowsError(try LibraryBackup.verify(copy.folder))
        try FileManager.default.createSymbolicLink(at:backup,withDestinationURL:original)
        XCTAssertThrowsError(try LibraryBackup.verify(copy.folder))
        try FileManager.default.removeItem(at:backup)
        try FileManager.default.copyItem(at:original,to:backup)
        XCTAssertEqual(try LibraryBackup.verify(copy.folder).manifest,copy.manifest)
        let folder = copy.dataFolder.appendingPathComponent("note-attachments")
        try FileManager.default.removeItem(at:folder)
        try FileManager.default.createSymbolicLink(at:folder,withDestinationURL:f.library.appendingPathComponent("note-attachments"))
        XCTAssertThrowsError(try LibraryBackup.verify(copy.folder))
    }

    func testBackupNeverOverwritesAnEarlierCopyAndRejectsNestedDestinations() throws {
        let f = try sample()
        let a = try LibraryBackup.write(f.snapshot,in:f.root)
        let b = try LibraryBackup.write(f.snapshot,in:f.root)
        XCTAssertFalse(a.folder == b.folder)
        XCTAssertEqual(try LibraryBackup.verify(a.folder).manifest,a.manifest)
        XCTAssertThrowsError(try LibraryBackup.write(f.snapshot,in:f.library))
        XCTAssertThrowsError(try LibraryBackup.write(f.snapshot,in:f.library.appendingPathComponent("Highlights")))
        let link = f.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:f.library)
        XCTAssertThrowsError(try LibraryBackup.write(f.snapshot,in:link))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath:f.root.path).contains(where:{$0.contains("staging")}))
    }

    func testCancellationLeavesNeitherIncompleteCopyNorStagingDirectory() async throws {
        let f = try sample()
        let job = Task.detached {
            try LibraryBackup.write(f.snapshot,in:f.root) { _,_,_ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { _ = try await job.value; XCTFail("cancelled write published a backup") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:f.root.path),["source"])
        XCTAssertTrue(f.image.originalAvailable)
    }

    func testBackupCanRestoreAMissingOriginalUsingTheOrdinaryRecoveryPicker() throws {
        let f = try sample()
        let result = try LibraryBackup.write(f.snapshot,in:f.root)
        let model = WebsiteCapture(storage:f.library,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{[]})
        try FileManager.default.removeItem(atPath:f.image.file)
        let report = try OriginalRecovery.scan(result.folder,wanted:[f.image.id])
        try model.repair(f.image.id,from:XCTUnwrap(report.matches[f.image.id]))
        let recovered = try XCTUnwrap(model.records.first)
        XCTAssertTrue(recovered.originalAvailable)
        XCTAssertEqual(try ShotRaster.digest(recovered.verifiedImage()),f.image.id)
        XCTAssertEqual(recovered.note,"检验图片备注")
        XCTAssertEqual(try LibraryBackup.verify(result.folder).manifest,result.manifest)
    }

    private func destination(in root:URL) -> LibraryBackup.RestoreTarget {
        let home = root.appendingPathComponent("empty-"+UUID().uuidString)
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let photos = WebsiteCapture(storage:home,preferences:prefs,cookies:{[]})
        let notes = Notes(directory:home,telemetryEnabled:false)
        let quotes = HighlightLibrary(folder:home.appendingPathComponent("Highlights"),home:home)
        quotes.reload(resolve:false)
        let vault = VaultSync(preferences:prefs,deviceURL:home.appendingPathComponent("unused"),cookies:{[]})
        return LibraryBackup.RestoreTarget(images:photos,notes:notes,highlights:quotes,topics:ResearchTopics(directory:home),vault:vault)
    }

    func testVerifiedImportRebindsLiveLedgersAndCanBeEditedAndReopenedOffline() async throws {
        let f = try sample()
        let copy = try LibraryBackup.write(f.snapshot,in:f.root)
        let target = destination(in:f.root)
        XCTAssertTrue(target.empty)
        try await LibraryBackup.restore(copy,into:target)
        let url = target.images.storage
        let photo = try XCTUnwrap(target.images.records.first)
        XCTAssertFalse(target.empty)
        XCTAssertTrue(photo.belongs(to:url))
        XCTAssertEqual(try ShotRaster.digest(photo.verifiedImage()),f.image.id)
        XCTAssertTrue(target.images.edit(photo.id,note:"导入后的编辑",tags:"存档"))
        let topic = try XCTUnwrap(target.topics.topics.first)
        XCTAssertTrue(target.topics.rename(topic.id,to:"导入后的主题"))
        let quote = try XCTUnwrap(target.highlights.items.first)
        XCTAssertTrue(target.highlights.annotate(quote.id,note:"导入后的批注"))
        var note = try XCTUnwrap(target.notes.records.first)
        note.markdown += "\n追加的内容"
        target.notes.edit(note)
        XCTAssertFalse(target.vault.automatic)
        XCTAssertFalse(target.images.automatic)
        XCTAssertFalse(FileManager.default.fileExists(atPath:url.appendingPathComponent("sync-base.json").path))
        let newNotes = Notes(directory:url,telemetryEnabled:false)
        XCTAssertTrue(newNotes.records.first?.markdown.contains("追加的内容") == true)
        let other = WebsiteCapture(storage:url,preferences:UserDefaults(suiteName: UUID().uuidString)!,cookies:{[]})
        XCTAssertEqual(other.records.first?.note,"导入后的编辑")
        XCTAssertEqual(ResearchTopics(directory:url).topics.first?.name,"导入后的主题")
        XCTAssertEqual(try HighlightDisk(folder:url.appendingPathComponent("Highlights")).load().0.first?.note,"导入后的批注")
        XCTAssertEqual(try LibraryBackup.verify(copy.folder).manifest,copy.manifest)
        do { try await LibraryBackup.restore(copy,into:target); XCTFail("existing library overwritten") }
        catch { XCTAssertTrue(error is CaptureFailure) }
        XCTAssertEqual(target.images.records.first?.note,"导入后的编辑")
    }

    func testImportDeclinesPrivateOrUnrecognizedDataEvenInAnApparentlyEmptyLibrary() async throws {
        let f = try sample()
        let copy = try LibraryBackup.write(f.snapshot,in:f.root)
        for extra in ["ShotStudio.noindex",".vault-device-token","sync-base.json","unknown-record","Highlights/new"] {
            let target = destination(in:f.root)
            let file = target.images.storage.appendingPathComponent(extra)
            let data = Data("existing-fixture".utf8)
            try data.write(to:file)
            do { try await LibraryBackup.restore(copy,into:target); XCTFail("ignored existing data") }
            catch { XCTAssertTrue(error is CaptureFailure) }
            XCTAssertEqual(try Data(contentsOf:file),data)
            XCTAssertTrue(target.images.records.isEmpty)
        }
        let sync = destination(in:f.root)
        sync.vault.automatic = true
        do { try await LibraryBackup.restore(copy,into:sync); XCTFail("active sync") }
        catch { XCTAssertFalse(sync.empty) }
        let workspace = destination(in:f.root)
        workspace.images.automatic = true
        do { try await LibraryBackup.restore(copy,into:workspace); XCTFail("active workspace") }
        catch { XCTAssertFalse(workspace.empty) }
    }

    func testImportChecksReviewedContentsAgainAndDoesNotReplaceAConcurrentEdit() async throws {
        let f = try sample()
        let copy = try LibraryBackup.write(f.snapshot,in:f.root)
        let target = destination(in:f.root)
        let extra = target.images.storage.appendingPathComponent("new-entry")
        do {
            try await LibraryBackup.restore(copy,into:target) { action,count,_ in
                if action == "导入", count == 1 { try? Data("new".utf8).write(to:extra) }
            }
            XCTFail("file created during verification must prevent import")
        } catch { XCTAssertTrue(error is CaptureFailure) }
        XCTAssertEqual(try Data(contentsOf:extra),Data("new".utf8))
        XCTAssertTrue(target.images.records.isEmpty)
        try FileManager.default.removeItem(at:extra)
        try Data("[]".utf8).write(to:copy.dataFolder.appendingPathComponent("notes.json"))
        do { try await LibraryBackup.restore(copy,into:target); XCTFail("modified backup restored") }
        catch { XCTAssertTrue(target.empty) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath:target.images.storage.path),["Highlights"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath:f.root.path).contains(where:{$0.hasPrefix(".zz-import-")}))
    }

    func testPartialBackupRetainsNamesAndAttachmentsOnImport() async throws {
        let f = try sample(omit:true)
        let copy = try LibraryBackup.write(f.snapshot,in:f.root)
        let checked = try LibraryBackup.verify(copy.folder)
        XCTAssertEqual(checked.unavailable.map(\.title),["截图.png","备份演练"])
        let target = destination(in:f.root)
        try await LibraryBackup.restore(checked,into:target)
        let photo = try XCTUnwrap(target.images.records.first)
        XCTAssertFalse(photo.originalAvailable)
        XCTAssertEqual(photo.note,"检验图片备注")
        XCTAssertEqual(target.notes.records.first?.attachments,[ShotRaster.digest(f.attachment)])
        XCTAssertEqual(target.highlights.items.count,1)
        XCTAssertEqual(target.topics.topics.count,1)
    }
}
