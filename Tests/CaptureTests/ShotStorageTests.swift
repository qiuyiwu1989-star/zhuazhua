import AppKit
import ScreenCaptureKit
import XCTest
@testable import Tendedero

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
}
