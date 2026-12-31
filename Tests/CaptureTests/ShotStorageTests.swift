import AppKit
import ScreenCaptureKit
import XCTest
@testable import Tendedero

@MainActor
private final class ImageDeliveryFixture:PromisedImageSource {
    var fileTypes = ["public.png"]
    var fileNames:[String] = []
    var folder:URL?
    var files:[(String,Data?)]
    var expired = false
    init(_ files:[(String,Data?)]) { self.files = files }
    func receive(in folder:URL,queue:OperationQueue,reader:@escaping @Sendable (URL,Error?) -> Void) {
        self.folder = folder
        guard !expired else { return }
        fileNames = files.map { $0.0 }
        for (name,bytes) in files {
            queue.addOperation {
                let url = folder.appendingPathComponent(name)
                do {
                    guard let bytes else { throw URLError(.cancelled) }
                    try bytes.write(to:url)
                    reader(url,nil)
                } catch { reader(url,error) }
            }
        }
    }
}

/// Spec 002. Every image is synthetic and every pasteboard has its own name.
@MainActor final class ShotStorageTests: XCTestCase {
    func fixture() throws -> (URL, NSPasteboard, Data) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let board = NSPasteboard.withUniqueName()
        addTeardownBlock {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at:folder)
        }
        let ctx = try XCTUnwrap(CGContext(data:nil,width:64,height:48,bitsPerComponent:8,bytesPerRow:0,
                                 space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red:0.8,green:0.2,blue:0.1,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:64,height:48))
        return (folder,board,try ShotRaster.png(XCTUnwrap(ctx.makeImage())))
    }
    let info = ShotOrigin(kind:.area,app:"Example",captured:Date(timeIntervalSince1970:1_800_001_000))

    func testTemporaryNeverCreatesRecordOrFile() throws {
        let (folder,board,png) = try fixture()
        let router = ShotDelivery(storage:.init(root:folder),board:board) { _,_ in XCTFail(); throw ShotRaster.invalid }
        let r = try router.deliver(png,origin:info,to:.temporary,copy:false)
        XCTAssertTrue(r.copied)
        XCTAssertNil(r.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath:folder.path))
        XCTAssertEqual(board.data(forType:.png),png)
        XCTAssertTrue(board.types?.contains(ShotClipboard.marker) == true)
        XCTAssertTrue(board.types?.contains(ShotClipboard.transient) == true)
        XCTAssertFalse(board.types?.contains(.fileURL) == true)
    }
    func testPrivateIsSeparateAndNeverCopiesOrArchives() throws {
        let (folder,board,png) = try fixture()
        let storage = ShotStorage(root:folder)
        let router = ShotDelivery(storage:storage,board:board) { _,_ in XCTFail(); throw ShotRaster.invalid }
        board.clearContents(); board.setString("original",forType:.string)
        let result = try router.deliver(png,origin:info,to:.personal,copy:true)
        let url = try XCTUnwrap(result.url)
        XCTAssertFalse(result.copied)
        XCTAssertEqual(board.string(forType:.string),"original")
        XCTAssertTrue(storage.owns(url))
        XCTAssertFalse(storage.owns(folder.appendingPathExtension("other")))
        XCTAssertEqual(try Data(contentsOf:url),png)
        let perms = try FileManager.default.attributesOfItem(atPath:url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms,0o600)
        XCTAssertThrowsError(try ShotStorage.create(Data([1]),at:url))
        XCTAssertEqual(try Data(contentsOf:url),png)
    }
    func testArchiveOnceSurvivesRestartAndRestore() throws {
        let (folder,board,png) = try fixture()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:folder,preferences:prefs,cookies:{[]})
        let router = ShotDelivery(storage:.init(root:folder.appendingPathComponent("local")),board:board) { data,origin in
            URL(fileURLWithPath:try model.store(data,source:nil,name:origin.filename,origin:origin,allowAutomatic:false).file)
        }
        let result = try router.deliver(png,origin:info,to:.library,copy:true)
        let url = try XCTUnwrap(result.url)
        XCTAssertTrue(result.copied)
        XCTAssertFalse(board.types?.contains(.fileURL) == true)
        XCTAssertEqual(try Data(contentsOf:url),png)
        let count = board.changeCount
        _ = try router.deliver(png,origin:info,to:.library,copy:false)
        XCTAssertEqual(count,board.changeCount)
        XCTAssertEqual(model.records.count,1)
        let restored = WebsiteCapture(storage:folder,preferences:prefs,cookies:{[]})
        XCTAssertEqual(restored.records.first?.shotOrigin,info)
        XCTAssertTrue(restored.records.first?.matchesSearch("example") == true)
        try FileManager.default.removeItem(at:url)
        _ = try restored.store(png,source:nil,name:"again",origin:nil,allowAutomatic:false)
        XCTAssertEqual(restored.records.count,1)
        XCTAssertEqual(try Data(contentsOf:url),png)
        XCTAssertEqual(restored.records[0].created,info.captured)
    }
    func testFailureAndLateCopyLeaveClipboardAlone() throws {
        let (folder,board,png) = try fixture()
        let router = ShotDelivery(storage:.init(root:folder),board:board) { _,_ in throw CocoaError(.fileWriteOutOfSpace) }
        let count = board.changeCount
        board.clearContents(); board.setString("new",forType:.string)
        XCTAssertThrowsError(try router.deliver(png,origin:info,to:.library,copy:true))
        XCTAssertThrowsError(try router.deliver(Data([0]),origin:info,to:.temporary,copy:true))
        XCTAssertFalse(ShotClipboard.put(png,on:board,ifUnchanged:count))
        XCTAssertEqual(board.string(forType:.string),"new")
    }
    func testFinderPromisesAreNeverRasterized() throws {
        let (_,board,png) = try fixture()
        for t in [NSPasteboard.PasteboardType.fileURL,.init("com.apple.pasteboard.promised-file-url"),.init("com.apple.pasteboard.promised-file-content-type")] {
            board.clearContents()
            let item = NSPasteboardItem()
            item.setString("file:///unavailable.jpg",forType:t)
            item.setData(png,forType:.png)
            board.writeObjects([item])
            XCTAssertNil(ShotRaster.clipboardBytes(board))
        }
        board.clearContents(); board.setData(png,forType:.png)
        XCTAssertEqual(ShotRaster.clipboardBytes(board),png)
    }
    func testDelayedFileAndWatcherRestartDoNotLoseOrReplay() async throws {
        let (folder,_,png) = try fixture()
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let old = folder.appendingPathComponent("old.png")
        try png.write(to:old)
        try FileManager.default.setAttributes([.creationDate:Date(timeIntervalSince1970:1_700_000_000)],ofItemAtPath:old.path)
        var events:[URL] = []
        let watcher = ScreenshotWatcher(folder:folder,anyImage:true,onNew:{ events.append($0) },onChange:{})
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(for:.milliseconds(280))
        let slow = folder.appendingPathComponent("slow.png")
        try Data().write(to:slow)
        try await Task.sleep(for:.milliseconds(490))
        XCTAssertTrue(events.isEmpty)
        let handle = try FileHandle(forWritingTo:slow)
        try handle.write(contentsOf:png); try handle.close()
        for _ in 0..<60 {
            if !events.isEmpty { break }
            try await Task.sleep(for:.milliseconds(50))
        }
        XCTAssertEqual(events.map { $0.resolvingSymlinksInPath().path },[slow.resolvingSymlinksInPath().path])
        try Data([0]).write(to:folder.appendingPathComponent("change.txt"))
        try await Task.sleep(for:.milliseconds(380))
        XCTAssertEqual(events.map { $0.resolvingSymlinksInPath().path },[slow.resolvingSymlinksInPath().path])
        watcher.stop()
        let next = ScreenshotWatcher(folder:folder,anyImage:true,onNew:{ events.append($0) },onChange:{})
        next.start()
        defer { next.stop() }
        try await Task.sleep(for:.milliseconds(350))
        XCTAssertEqual(events.count,1)
    }
    func testInvalidDataAndChangedOriginalAreNotArchived() throws {
        let (folder,_,png) = try fixture()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:folder,preferences:prefs,cookies:{ [] })
        let file = folder.appendingPathComponent("fake.png")
        try Data("not an image".utf8).write(to:file)
        XCTAssertNil(model.stage(file))
        XCTAssertTrue(model.records.isEmpty)
        try png.write(to:file)
        _ = try XCTUnwrap(model.stage(file,allowAutomatic:false))
        let stored = try XCTUnwrap(model.records.first)
        let location = URL(fileURLWithPath:stored.file)
        try Data([42]).write(to:location)
        XCTAssertNil(model.stage(file,allowAutomatic:false))
        XCTAssertEqual(try Data(contentsOf:location),Data([42]))
        XCTAssertEqual(model.records.count,1)
    }
    func testPasteboardPrivacyMarkersAndLocalText() throws {
        let (_,board,_) = try fixture()
        XCTAssertTrue(ShotClipboard.text("local fixture",on:board,localOnly:true))
        XCTAssertTrue(board.types?.contains(ShotClipboard.transient) == true)
        XCTAssertTrue(board.types?.contains(ShotClipboard.marker) == true)
        XCTAssertFalse(ClipboardWatcher.shouldCollect(board.types ?? []))
        for t in [ShotClipboard.marker,ShotClipboard.transient,.fileURL,.string,
                  .init("org.nspasteboard.ConcealedType"),.init("public.file-url"),
                  .init("com.apple.pasteboard.promised-file-url"),.init("NSFilesPromisePboardType")] {
            XCTAssertFalse(ClipboardWatcher.shouldCollect([t,.png]))
        }
        XCTAssertTrue(ClipboardWatcher.shouldCollect([.png]))
    }
    func testSymlinksCannotExposePrivateFiles() throws {
        let (folder,_,png) = try fixture()
        let storage = ShotStorage(root:folder.appendingPathComponent("local"))
        let file = try storage.savePrivate(png,origin:info)
        let link = folder.appendingPathComponent("ordinary.png")
        try FileManager.default.createSymbolicLink(at:link,withDestinationURL:file)
        XCTAssertTrue(storage.owns(link))
        let external = folder.appendingPathComponent("outside.png")
        try png.write(to:external)
        let inside = storage.privateFolder.appendingPathComponent("ordinary.png")
        try FileManager.default.createSymbolicLink(at:inside,withDestinationURL:external)
        XCTAssertTrue(storage.owns(inside))
        XCTAssertFalse(storage.owns(external))
    }

    func testScreenCheckSeparatesPreflightServiceAndActualDenial() {
        XCTAssertEqual(ScreenCheck.preflight(false),.unconfirmed)
        XCTAssertFalse(ScreenCheck.preflight(false) == .denied)
        XCTAssertTrue(ScreenCheck.preflight(true).ready)
        XCTAssertEqual(ScreenCheck.service(displayCount:1),.verified)
        XCTAssertFalse(ScreenCheck.service(displayCount:0).ready)
        let declined = NSError(domain:SCStreamErrorDomain,code:SCStreamError.Code.userDeclined.rawValue)
        XCTAssertEqual(ScreenCheck.failure(declined),.denied)
        let unrelated = NSError(domain:"test",code:declined.code)
        XCTAssertFalse(ScreenCheck.failure(unrelated) == .denied)
        XCTAssertFalse(ScreenCheck.failure(NSError(domain:SCStreamErrorDomain,code:-3802)) == .denied)
    }

    func testUnresolvedFileAndConcealedPasteNeverImportAnIconOrPath() throws {
        let (folder,board,png) = try fixture()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:folder,preferences:prefs,cookies:{[]})
        let notes = Notes(directory:folder,telemetryEnabled:false)
        let vault = VaultSync(preferences:prefs,deviceURL:folder.appendingPathComponent("unused"),cookies:{[]})
        let input = CaptureImport(model:model,vault:vault,notes:notes)
        for kind in ["com.apple.pasteboard.promised-file-url","org.nspasteboard.ConcealedType",
                     "org.nspasteboard.TransientType","com.agilebits.onepassword"] {
            let item = NSPasteboardItem()
            item.setString("not the original",forType:.string)
            item.setString("1",forType:.init(kind))
            item.setData(png,forType:.tiff)
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            XCTAssertFalse(input.paste(board))
            XCTAssertTrue(notes.records.isEmpty)
            XCTAssertTrue(model.records.isEmpty)
        }
        let item = NSPasteboardItem()
        item.setString(folder.appendingPathComponent("missing.jpg").absoluteString,forType:.fileURL)
        item.setData(png,forType:.png)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))
        XCTAssertFalse(input.paste(board))
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertTrue(notes.records.isEmpty)
    }

    func testPastePreservesImageBytesAndNeverStoresATemporarySourcePath() throws {
        let (folder,board,png) = try fixture()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:folder,preferences:prefs,cookies:{[]})
        let vault = VaultSync(preferences:prefs,deviceURL:folder.appendingPathComponent("unused"),cookies:{[]})
        let input = CaptureImport(model:model,vault:vault,notes:Notes(directory:folder,telemetryEnabled:false))
        var linked:URL?
        input.onImported = { linked = $0 }
        board.clearContents(); board.setData(png,forType:.png)
        XCTAssertTrue(input.paste(board,imagesOnly:true))
        XCTAssertTrue(input.paste(board,imagesOnly:true))
        let row = try XCTUnwrap(model.records.first)
        XCTAssertEqual(row.file,row.source)
        XCTAssertEqual(try row.verifiedImage(),png)
        XCTAssertEqual(row.file,linked?.path)
        XCTAssertEqual(model.records.count,1)
        XCTAssertFalse(vault.busy)
        XCTAssertTrue(input.message?.contains("已收过") == true)
    }

    func testDragBatchPreservesRealFilesOverIconPreviewAndReportsPartialResult() throws {
        let (folder,board,png) = try fixture()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:folder,preferences:prefs,cookies:{[]})
        let vault = VaultSync(preferences:prefs,deviceURL:folder.appendingPathComponent("unused"),cookies:{[]})
        let input = CaptureImport(model:model,vault:vault,notes:Notes(directory:folder,telemetryEnabled:false))
        let first = folder.appendingPathComponent("first.png")
        try png.write(to:first)
        let second = folder.appendingPathComponent("unavailable.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data:png))
        let icon = try XCTUnwrap(bitmap.representation(using:.jpeg,properties:[:]))
        let items = [first,second].map { url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString,forType:.fileURL)
            item.setData(icon,forType:.tiff)
            return item
        }
        board.clearContents()
        XCTAssertTrue(board.writeObjects(items))
        XCTAssertTrue(input.paste(board))
        XCTAssertEqual(model.records.count,1)
        XCTAssertEqual(try model.records.first?.verifiedImage(),png)
        XCTAssertTrue(input.message?.contains("1 项未导入") == true)
        XCTAssertFalse(vault.busy)
    }

    func testWatcherAcceptsReplacementAtSamePathOnceAndIgnoresLinks() async throws {
        let (folder,_,png) = try fixture()
        let fm = FileManager.default
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        let fixed = folder.appendingPathComponent("shot.png")
        let fixtureDir = folder.appendingPathComponent("old")
        try fm.createDirectory(at:fixtureDir,withIntermediateDirectories:true)
        let first = fixtureDir.appendingPathComponent("previous.png")
        try png.write(to:first)
        var arrivals:[URL] = []
        let watcher = ScreenshotWatcher(folder:folder,anyImage:true,onNew:{ arrivals.append($0) },onChange:{})
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(for:.milliseconds(350))
        try png.write(to:fixed,options:.atomic)
        for _ in 0..<50 {
            if !arrivals.isEmpty { break }
            try await Task.sleep(for:.milliseconds(60))
        }
        XCTAssertEqual(arrivals.map(\.lastPathComponent),["shot.png"])
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data:png))
        let jpeg = try XCTUnwrap(bitmap.representation(using:.jpeg,properties:[:]))
        try jpeg.write(to:fixed,options:.atomic)
        try fm.createSymbolicLink(at:folder.appendingPathComponent("alias.png"),withDestinationURL:first)
        for _ in 0..<50 {
            if arrivals.count > 1 { break }
            try await Task.sleep(for:.milliseconds(60))
        }
        try Data([1]).write(to:folder.appendingPathComponent("change.txt"))
        try await Task.sleep(for:.milliseconds(430))
        XCTAssertEqual(arrivals.map(\.lastPathComponent),["shot.png","shot.png"])
    }

    func testWatcherReopensRenamedFolderAndSkipsHistoricalReplacement() async throws {
        let (folder,_,png) = try fixture()
        let fm = FileManager.default
        let watched = folder.appendingPathComponent("watched")
        try fm.createDirectory(at:watched,withIntermediateDirectories:true)
        var arrivals:[String] = []
        let watcher = ScreenshotWatcher(folder:watched,anyImage:true,onNew:{ arrivals.append($0.lastPathComponent) },onChange:{})
        watcher.start()
        defer { watcher.stop() }
        try await Task.sleep(for:.milliseconds(320))
        try fm.moveItem(at:watched,to:folder.appendingPathComponent("disconnected"))
        try await Task.sleep(for:.milliseconds(400))
        try fm.createDirectory(at:watched,withIntermediateDirectories:true)
        let old = watched.appendingPathComponent("previous.png")
        try png.write(to:old)
        try fm.setAttributes([.creationDate:Date(timeIntervalSince1970:1_700_000_000)],ofItemAtPath:old.path)
        try png.write(to:watched.appendingPathComponent("after.png"))
        for _ in 0..<80 {
            if !arrivals.isEmpty { break }
            try await Task.sleep(for:.milliseconds(65))
        }
        XCTAssertEqual(arrivals,["after.png"])
        watcher.stop()
        try png.write(to:watched.appendingPathComponent("after-stop.png"))
        try await Task.sleep(for:.milliseconds(450))
        XCTAssertEqual(arrivals,["after.png"])
    }

    func testClipboardPinsAndEditsStayOnThisMac() throws {
        let (folder,board,png) = try fixture()
        let path = Inbox.folder.appendingPathComponent("Clipboard isolated.png")
        XCTAssertEqual(ShotStorage.destinationForCopy(of:path),.personal)
        XCTAssertEqual(ShotStorage.destinationForCopy(of:ShotStorage.standard.privateFolder.appendingPathComponent("test.png")),.personal)
        XCTAssertEqual(ShotStorage.destinationForCopy(of:folder.appendingPathComponent("Clipboard isolated.png")),.library)
        XCTAssertEqual(ShotStorage.destinationForCopy(of:Inbox.folder.appendingPathComponent("screenshot.png")),.library)
        XCTAssertTrue(ShotClipboard.put(png,on:board,temporary:ShotStorage.destinationForCopy(of:path) != .library))
        XCTAssertTrue(ShotClipboard.isRestricted(board))
        XCTAssertTrue(board.types?.contains(ShotClipboard.transient) == true)
        XCTAssertFalse(board.types?.contains(.fileURL) == true)
    }

    func testScreenReactivationKeepsMeasuredResultAndSurfacesContradictoryHints() {
        let permission = ScreenPermission()
        permission.refresh(preflight:false)
        XCTAssertEqual(permission.state,.unconfirmed)
        permission.record(.verified)
        let time = permission.lastTested
        permission.refresh(preflight:false)
        XCTAssertEqual(permission.state,.verified)
        XCTAssertEqual(permission.lastTested,time)
        XCTAssertTrue(permission.preflightDiffers)
        permission.refresh(preflight:true)
        XCTAssertFalse(permission.preflightDiffers)
        permission.record(.denied)
        permission.refresh(preflight:true)
        XCTAssertEqual(permission.state,.denied)
        XCTAssertTrue(permission.preflightDiffers)
        permission.record(.verified)
        XCTAssertFalse(permission.preflightDiffers)
    }

    func testPromisedFileBatchKeepsOriginalBytesAndNeverArchivesTheStagingURL() async throws {
        let (folder,_,png) = try fixture()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:folder,preferences:prefs,cookies:{[]})
        let input = CaptureImport(model:model,vault:VaultSync(preferences:prefs,deviceURL:folder.appendingPathComponent("none"),cookies:{[]}),
                                notes:Notes(directory:folder,telemetryEnabled:false))
        let provider = ImageDeliveryFixture([("原图.png",png),("另存.png",png),("错误.png",Data([1,2,3])),("取消.png",nil)])
        XCTAssertTrue(input.receive([provider]))
        let staging = try XCTUnwrap(provider.folder)
        XCTAssertTrue(staging.lastPathComponent.hasPrefix(".incoming-"))
        for _ in 0..<200 where FileManager.default.fileExists(atPath:staging.path) {
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath:staging.path))
        XCTAssertEqual(model.records.count,1)
        let record = try XCTUnwrap(model.records.first)
        XCTAssertEqual(try record.verifiedImage(),png)
        XCTAssertEqual(record.source,record.file)
        XCTAssertFalse(record.file.contains(".incoming-"))
        XCTAssertTrue(input.message?.contains("2 张未收到") == true)
        XCTAssertEqual(WebsiteCapture(storage:folder,preferences:prefs,cookies:{[]}).records,[record])
    }

    func testPromisedFileCleanupAndIsolation() async throws {
        let (root,_,png) = try fixture()
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        let model = WebsiteCapture(storage:root,preferences:prefs,cookies:{[]})
        let input = CaptureImport(model:model,vault:VaultSync(preferences:prefs,deviceURL:root.appendingPathComponent("none"),cookies:{[]}),
                                notes:Notes(directory:root,telemetryEnabled:false))
        let provider = ImageDeliveryFixture([])
        provider.fileTypes = ["public.plain-text"]
        XCTAssertFalse(input.receive([provider]))
        XCTAssertNil(provider.folder)
        provider.fileTypes = ["public.jpeg"]
        provider.expired = true
        XCTAssertTrue(input.receive([provider],timeout:.milliseconds(45)))
        let temporary = try XCTUnwrap(provider.folder)
        for _ in 0..<120 where FileManager.default.fileExists(atPath:temporary.path) { try await Task.sleep(for:.milliseconds(10)) }
        XCTAssertTrue(model.records.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath:temporary.path))
        let staging = try PromisedImageFolder(in:root)
        let outside = root.appendingPathComponent("alone.png")
        try png.write(to:outside)
        XCTAssertThrowsError(try staging.read(outside))
        let direct = staging.url.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at:direct,withDestinationURL:outside)
        XCTAssertThrowsError(try staging.read(direct))
        let hard = staging.url.appendingPathComponent("hard.png")
        try FileManager.default.linkItem(at:outside,to:hard)
        XCTAssertThrowsError(try staging.read(hard))
        staging.remove()
        XCTAssertEqual(try Data(contentsOf:outside),png)
    }
}
