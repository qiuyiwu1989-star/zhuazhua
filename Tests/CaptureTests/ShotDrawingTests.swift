import AppKit
import XCTest
@testable import Tendedero

@MainActor final class ShotDrawingTests:XCTestCase {
    private func image() throws -> CGImage {
        let ctx = try XCTUnwrap(ShotDrawing.context(width:320,height:200))
        ctx.setFillColor(CGColor(srgbRed:1,green:1,blue:1,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:320,height:200))
        ctx.setFillColor(CGColor(srgbRed:1,green:0,blue:0,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:160,height:80))
        ctx.setFillColor(CGColor(srgbRed:0,green:0,blue:1,alpha:1))
        ctx.fill(CGRect(x:0,y:120,width:160,height:80))
        return try XCTUnwrap(ctx.makeImage())
    }
    private func pixel(_ image:CGImage,_ x:Int,_ y:Int) throws -> [UInt8] {
        let pixel = try XCTUnwrap(image.cropping(to:CGRect(x:x,y:image.height-1-y,width:1,height:1)))
        let ctx = try XCTUnwrap(ShotDrawing.context(width:1,height:1))
        ctx.draw(pixel,in:CGRect(x:0,y:0,width:1,height:1))
        let storage = try XCTUnwrap(ctx.data).assumingMemoryBound(to:UInt8.self)
        return Array(UnsafeBufferPointer(start:storage,count:4))
    }
    private func mark(_ type:ShotTool) -> ShotMark {
        ShotMark(tool:type,ink:.green,weight:4,points:[.init(x:20.2,y:10.3),.init(x:98.5,y:63.4)],text:"32")
    }
    func testAllToolsDrawAndRetainResolution() throws {
        let original = try image()
        let before = try ShotRaster.png(original)
        for type in ShotTool.allCases where type != .mosaic {
            let changed = try ShotDrawing.render(original,marks:[mark(type)])
            XCTAssertEqual(changed.width,320)
            XCTAssertEqual(changed.height,200)
            XCTAssertFalse(try ShotRaster.png(changed) == before, type.rawValue)
            XCTAssertEqual(try pixel(changed,310,195),[255,255,255,255])
        }
        XCTAssertEqual(try ShotRaster.png(original),before)
    }
    func testOpaqueMaskWinsOverMosaicAndSurvivesPNG() throws {
        let base = try image()
        let result = try ShotDrawing.render(base,marks:[mark(.cover),mark(.mosaic),mark(.rectangle)])
        let output = try ShotRaster.image(ShotRaster.png(result))
        for (x,y) in [(20,10),(40,34),(98,63)] {
            let value = try pixel(output,x,y)
            XCTAssertEqual(value[3],255)
            XCTAssertTrue(value[0]<25 && value[1]<25 && value[2]<25)
        }
        XCTAssertEqual(try pixel(output,40,135),[0,0,255,255])
        XCTAssertEqual(try pixel(base,40,34),[255,0,0,255])
    }
    func testMosaicUsesSelectedPixelsNotOppositeEdge() throws {
        let source = try image()
        let mosaic = try ShotDrawing.render(source,marks:[mark(.mosaic)])
        XCTAssertEqual(try pixel(mosaic,40,30),[255,0,0,255])
        XCTAssertEqual(try pixel(mosaic,40,160),[0,0,255,255])
        var cross = mark(.mosaic)
        cross.points = [CGPoint(x:125,y:10),CGPoint(x:194,y:64)]
        let mix = try ShotDrawing.render(source,marks:[cross])
        XCTAssertFalse(try ShotRaster.png(source) == ShotRaster.png(mix))
    }
    func testUndoRedoAndNewBranch() {
        var h = ShotHistory()
        h.add(mark(.pen)); h.add(mark(.number)); h.add(mark(.cover))
        XCTAssertEqual(h.nextNumber,2)
        h.undoLast(); h.undoLast(); XCTAssertEqual(h.nextNumber,1)
        h.redoLast(); XCTAssertEqual(h.marks,[mark(.pen),mark(.number)])
        h.undoLast(); h.add(mark(.ellipse)); h.redoLast()
        XCTAssertEqual(h.marks,[mark(.pen),mark(.ellipse)])
        XCTAssertTrue(h.redo.isEmpty)
        h.undoLast(); h.undoLast(); h.undoLast(); XCTAssertTrue(h.marks.isEmpty)
    }
    func testLayerReopenPrivateBoundaryAndTempNoFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let storage = ShotStorage(root:root)
        let marks = [mark(.arrow),mark(.cover)]
        let source = try image(), original = try ShotRaster.png(source)
        let flat = try ShotRaster.png(ShotDrawing.render(source,marks:marks))
        try storage.saveLayers(original:original,result:flat,marks:marks,to:.temporary)
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.path))
        try storage.saveLayers(original:original,result:flat,marks:marks,to:.personal)
        XCTAssertNil(storage.reopen(flat,destination:.library))
        XCTAssertNil(storage.reopen(flat,destination:.temporary))
        let local = try XCTUnwrap(storage.reopen(flat,destination:.personal))
        XCTAssertEqual(local.0,original)
        XCTAssertEqual(local.1,marks)
        XCTAssertEqual(try ShotRaster.png(ShotDrawing.render(ShotRaster.image(local.0),marks:local.1)),flat)
        try storage.saveLayers(original:original,result:flat,marks:marks,to:.library)
        let shared = try XCTUnwrap(storage.reopen(flat,destination:.library))
        XCTAssertEqual(shared.1,marks)
        let json = storage.layers.appendingPathComponent("library-" + ShotRaster.digest(flat) + ".json")
        try Data("broken".utf8).write(to:json)
        XCTAssertNil(storage.reopen(flat,destination:.library))
        XCTAssertNotNil(storage.reopen(flat,destination:.personal))
    }
    func testInvalidGeometryCannotExport() throws {
        let source = try image()
        var m = mark(.cover)
        m.points = [CGPoint(x:100,y:99),CGPoint(x:321,y:199)]
        XCTAssertThrowsError(try ShotDrawing.render(source,marks:[m]))
        XCTAssertThrowsError(try ShotDrawing.render(source,marks:Array(repeating:mark(.number),count:1001)))
        XCTAssertNil(ShotDrawing.context(width:9000,height:9000))
        XCTAssertNil(ShotDrawing.context(width:Int.max,height:2))
        XCTAssertThrowsError(try ShotRaster.image(Data([1,2,3])))
    }
    func testRetinaCoordinatesClippingAndMirroredDisplays() {
        let screen = CGSize(width:1000,height:800), pixels = CGSize(width:2000,height:1600)
        let rect = ShotGeometry.rect(CGPoint(x:140,y:120),CGPoint(x:50,y:40))
        XCTAssertEqual(ShotGeometry.pixelRect(rect,display:screen,pixels:pixels),CGRect(x:100,y:1360,width:180,height:160))
        XCTAssertNil(ShotGeometry.pixelRect(.zero,display:screen,pixels:pixels))
        XCTAssertNil(ShotGeometry.pixelRect(CGRect(x:1100,y:800,width:1,height:2),display:screen,pixels:pixels))
        XCTAssertEqual(ShotGeometry.pixelRect(CGRect(x:-20,y:790,width:30,height:40),display:screen,pixels:pixels),CGRect(x:0,y:0,width:20,height:20))
        let left = CGRect(x:-1280,y:100,width:1280,height:960)
        XCTAssertEqual(ShotGeometry.local(CGRect(x:-1240,y:-80,width:300,height:150),on:left,top:900),CGRect(x:40,y:730,width:300,height:150))
        let top = CGRect(x:0,y:900,width:1280,height:960)
        XCTAssertEqual(ShotGeometry.local(CGRect(x:12,y:-300,width:120,height:100),on:top,top:900),CGRect(x:12,y:200,width:120,height:100))
    }
    func testLetterboxAndPinPlacement() {
        let target = CGRect(x:0,y:0,width:400,height:400)
        let size = CGSize(width:1400,height:700)
        let r = ShotGeometry.fit(size,in:target)
        XCTAssertEqual(r,CGRect(x:0,y:100,width:400,height:200))
        XCTAssertEqual(ShotGeometry.point(CGPoint(x:-10,y:300),in:r,size:size),CGPoint(x:0,y:700))
        XCTAssertEqual(ShotGeometry.point(CGPoint(x:200,y:200),in:r,size:size),CGPoint(x:700,y:350))
        let safe = CGRect(x:-1200,y:-25,width:1150,height:700)
        let frame = ShotPin.clamp(CGRect(x:-20,y:690,width:200,height:100),in:safe)
        XCTAssertTrue(safe.contains(frame))
        XCTAssertEqual(frame.maxX,safe.maxX); XCTAssertEqual(frame.maxY,safe.maxY)
        XCTAssertEqual(ShotPin.fitted(size,in:target),0.12)
    }
    func testEditorDeliveryHappensOnlyOnFinish() async throws {
        let base = try image()
        let info = ShotOrigin(kind:.area,app:"Source",captured:Date())
        let editor = ShotEditor(image:base,marks:[],origin:info,destination:.library,existing:false,autoCopy:true)
        var saved:[Data] = []
        editor.onDone = { png,_,marks,origin,dest,copy in
            saved.append(png)
            XCTAssertEqual(marks.count,1); XCTAssertEqual(dest,.library)
            XCTAssertTrue(origin.edited); XCTAssertTrue(copy)
        }
        editor.add(mark(.cover)); editor.undo(); editor.redo()
        XCTAssertTrue(saved.isEmpty)
        XCTAssertTrue(editor.changed)
        editor.finish(); editor.finish()
        for _ in 0..<200 {
            if !editor.exporting { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertEqual(saved.count,1)
        let png = try XCTUnwrap(saved.first)
        let result = try ShotRaster.image(png)
        XCTAssertTrue(try pixel(result,40,30)[0] < 25)
        XCTAssertEqual(try pixel(base,40,30)[0],255)
    }
    func testEditorSaveErrorDoesNotLoseMarks() async throws {
        let editor = ShotEditor(image:try image(),marks:[],origin:.init(kind:.window,app:nil,captured:Date()),destination:.personal,existing:true,autoCopy:false)
        editor.add(mark(.arrow))
        editor.onDone = { _,_,_,_,_,_ in throw CocoaError(.fileWriteOutOfSpace) }
        editor.finish()
        for _ in 0..<200 {
            if !editor.exporting { break }
            try await Task.sleep(for:.milliseconds(10))
        }
        XCTAssertNotNil(editor.message)
        XCTAssertTrue(editor.canUndo)
        XCTAssertEqual(editor.history.marks,[mark(.arrow)])
    }
    func testShortcutsAreOptInAndRegionUnchanged() {
        let prefs = UserDefaults(suiteName: UUID().uuidString)!
        for action in [CaptureAction.shotEdit,.shotPersonal,.shotTemp,.shotWindow,.shotDisplay,.pinLast,.pinToggle] {
            XCTAssertNil(action.shortcut(in:prefs))
        }
        let custom = Shortcut(keyCode:1,modifiers:[.command,.shift],key:"s")
        CaptureAction.region.save(custom,in:prefs)
        XCTAssertEqual(CaptureAction.region.shortcut(in:prefs),custom)
    }
}
