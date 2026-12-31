import AppKit
import SwiftUI
import ScreenCaptureKit
@testable import Tendedero

@main @MainActor
struct StudioSmoke {
    struct Failure: Error { let message:String }
    static func check(_ yes:Bool,_ message:String) throws {
        if !yes { throw Failure(message:message) }
        print("PASS " + message)
    }
    static func main() {
        setbuf(stdout,nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline:.now() + 30) { print("FAIL watchdog"); exit(2) }
        Task { @MainActor in
            do { try await verify(); print("PASS Shot Studio smoke test"); exit(0) }
            catch { print("FAIL",error); exit(1) }
        }
        app.run()
    }
    static func fixture() throws -> CGImage {
        guard let ctx = ShotDrawing.context(width:1320,height:760) else { throw ShotRaster.invalid }
        ctx.setFillColor(CGColor(srgbRed:0.976,green:0.97,blue:0.94,alpha:1))
        ctx.fill(CGRect(x:0,y:0,width:1320,height:760))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        let ink = NSColor(srgbRed:0.09,green:0.18,blue:0.18,alpha:1)
        func text(_ value:String,_ x:Int,_ y:Int,_ size:CGFloat,_ weight:NSFont.Weight = .medium) {
            (value as NSString).draw(at:CGPoint(x:x,y:y),withAttributes:[.font:NSFont.systemFont(ofSize:size,weight:weight),.foregroundColor:ink])
        }
        text("FIELD NOTES     /     012",80,648,26,.bold)
        text("观察，记录，再创造。",80,495,76,.bold)
        text("SCREENSHOT STUDIO",82,420,32)
        let colors:[NSColor] = [ink,.systemIndigo,.systemOrange]
        for (i,c) in colors.enumerated() {
            c.setFill()
            NSBezierPath(roundedRect:CGRect(x:82+i*390,y:112,width:357,height:224),xRadius:22,yRadius:22).fill()
        }
        text("01    收藏",82,56,26); text("02    标注",472,56,26); text("03    同步",862,56,26)
        guard let image = ctx.makeImage() else { throw ShotRaster.invalid }
        return image
    }
    static func preview(_ view:NSView,_ name:String) throws {
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in:view.bounds) else { throw ShotRaster.invalid }
        view.cacheDisplay(in:view.bounds,to:bitmap)
        let base = URL(fileURLWithPath:ProcessInfo.processInfo.environment["QA_SCREENSHOTS"]!)
        guard let image = bitmap.cgImage, let ctx = ShotDrawing.context(width:Int(view.bounds.width),height:Int(view.bounds.height)) else { throw ShotRaster.invalid }
        let isDark = view.effectiveAppearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
        ctx.setFillColor(CGColor(gray:isDark ? 0.16 : 0.96,alpha:1))
        ctx.fill(view.bounds)
        ctx.draw(image,in:view.bounds)
        try ShotRaster.png(ctx.makeImage()!).write(to:base.appendingPathComponent(name+".png"))
        try check(image.width > 0 && image.height > 0,"render "+name)
    }
    static func libraryPreviews(_ card:CaptureRecord) async throws {
        let model = WebsiteCapture.shared
        var local = card
        local.name = "观察，记录，再创造.png"
        local.note = "用三种颜色记录观察、标注和同步。"
        local.tags = "观察, 设计"
        local.ocrText = "观察，记录，再创造。"
        local.remoteConflict = RemoteLibrary.Picture(digest:card.id,name:local.name,note:"用图片和文字建立新的联系。",
                tags:"学习, 设计",ocr:local.ocrText!,collectedAt:"2026-01-01T02:00:00Z",
                modifiedAt:"2026-01-02T04:00:00Z",mime:"image/png")
        var missing = CaptureRecord(id:String(repeating:"0",count:64),source:"",file:WebsiteCapture.directory.appendingPathComponent(String(repeating:"0",count:64)+".png").path,
                                    name:"旧图.png",created:Date())
        missing.state = "待重试"
        model.records = [local,missing]
        model.page = 1
        let q = Highlight(text:"这张照片里有什么值得留下来的？",note:"把观察写在旁边，保留原来的画面。",source:"观察笔记")
        var updated = q
        updated.note = "先描述看到的细节，再写自己的判断。"
        let change = try LibraryDifference(key:"quote:"+q.id,local:encodeSync(q),base:nil,
                                            cloud:Revision(rev:2,value:encodeSync(updated)))
        VaultSync.shared.differences = [change]
        let window = NSWindow(contentRect:NSRect(x:50,y:100,width:900,height:580),styleMask:[.titled,.closable],
                              backing:.buffered,defer:false)
        window.isReleasedWhenClosed = false
        let settings = NSHostingView(rootView:CaptureSettingsView(model:model))
        settings.sizingOptions = []
        window.appearance = NSAppearance(named:.darkAqua)
        window.contentView = settings
        window.orderFrontRegardless()
        try await Task.sleep(for:.milliseconds(350))
        try preview(settings,"sync")
        model.checkOriginals()
        for _ in 0..<100 where model.auditProgress != nil { try await Task.sleep(for:.milliseconds(10)) }
        try check(model.auditReport?.verified == 1 && model.auditReport?.missing == 1,"originals verified off the main thread")
        try await Task.sleep(for:.milliseconds(150))
        try preview(settings,"audit")
        model.showRecords(.all,first:card.id)
        try await Task.sleep(for:.milliseconds(300))
        try preview(settings,"history")
        try check(model.selection == local.id,"history selects requested row")
        model.showRecords(.missing,first:missing.id)
        try await Task.sleep(for:.milliseconds(200))
        try check(model.selection == missing.id,"filtered history selects missing original")
        try preview(settings,"missing")
        window.appearance = NSAppearance(named:.aqua)
        let compare = NSHostingView(rootView:PictureComparison(record:local,model:model,vault:.shared))
        window.contentView = compare
        try await Task.sleep(for:.milliseconds(150))
        try preview(compare,"compare")
        let review = NSHostingView(rootView:LibraryComparison(difference:change,vault:.shared,notes:.shared))
        window.contentView = review
        try await Task.sleep(for:.milliseconds(180))
        try preview(review,"review")
        VaultSync.shared.differences = []
        let lookup = NSHostingView(rootView:OriginalRecoveryView(model:model))
        window.contentView = lookup
        window.setContentSize(CGSize(width:540,height:390))
        try await Task.sleep(for:.milliseconds(120))
        try preview(lookup,"recovery")
        try check(model.records == [local,missing],"browsing versions and recovery changes nothing")
        let backup = NSHostingView(rootView:LibraryBackupView(model:model,notes:.shared,highlights:.shared,
            topics:.shared,vault:.shared,backup:model.backup))
        window.contentView = backup
        window.setContentSize(CGSize(width:552,height:430))
        try await Task.sleep(for:.milliseconds(150))
        try preview(backup,"backup")
        let directory = WebsiteCapture.directory.deletingLastPathComponent().appendingPathComponent("samples")
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        let snapshot = try LibraryBackup.Snapshot(images:model,notes:.shared,quotes:.shared,topics:.shared)
        model.backup.start(directory,snapshot:snapshot)
        for _ in 0..<240 where model.backup.running { try await Task.sleep(for:.milliseconds(30)) }
        guard let copy = model.backup.result, !model.backup.running else { throw Failure(message:model.backup.status) }
        try check(copy.manifest.summary.missingImages == [missing.id],"backup exposes a missing original")
        model.backup.start(copy.folder,snapshot:nil)
        for _ in 0..<240 where model.backup.running { try await Task.sleep(for:.milliseconds(30)) }
        try check(model.backup.result?.manifest == copy.manifest,"independent backup verification")
        try await Task.sleep(for:.milliseconds(150))
        try preview(backup,"backup-verified")
        let gaps = NSHostingView(rootView:MissingBackupFiles(copy:copy))
        window.contentView = gaps
        window.setContentSize(CGSize(width:560,height:344))
        try await Task.sleep(for:.milliseconds(150))
        try preview(gaps,"backup-missing")
        window.close()
    }
    static func surface(_ view:NSView) -> ShotSurface? {
        if let surface = view as? ShotSurface { return surface }
        return view.subviews.lazy.compactMap(surface).first
    }
    static func draw(_ view:NSView,from:CGPoint,to:CGPoint) throws {
        guard let w = view.window else { throw ShotRaster.invalid }
        for (type,p) in [(NSEvent.EventType.leftMouseDown,from),(.leftMouseDragged,to),(.leftMouseUp,to)] {
            guard let event = NSEvent.mouseEvent(with:type,location:view.convert(p,to:nil),modifierFlags:[],timestamp:0,
                    windowNumber:w.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:0.5) else { throw ShotRaster.invalid }
            switch type {
            case .leftMouseDown: view.mouseDown(with:event)
            case .leftMouseDragged: view.mouseDragged(with:event)
            default: view.mouseUp(with:event)
            }
        }
    }
    static func verify() async throws {
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"],
              WebsiteCapture.directory.path.hasPrefix(home + "/") else {
            throw Failure(message:"must run with the isolated QA home")
        }
        try await checkLogin(home:home)
        let sample = try fixture()
        let origin = ShotOrigin(kind:.area,app:"QA",captured:Date())
        let editor = ShotEditor(image:sample,marks:[],origin:origin,destination:.library,existing:false,autoCopy:false)
        var result:Data?
        editor.onDone = { png,_,_,_,_,_ in result = png }
        editor.present()
        try await Task.sleep(for:.milliseconds(350))
        guard let window = editor.window,let view = window.contentView,let canvas = surface(view) else { throw Failure(message:"no canvas") }
        try check(canvas.bounds.width > 300,"real editor canvas has room")
        let k = canvas.bounds.width / 1320
        editor.tool = .rectangle
        try draw(canvas,from:CGPoint(x:63*k,y:482*k),to:CGPoint(x:848*k,y:606*k))
        editor.tool = .arrow
        try draw(canvas,from:CGPoint(x:1080*k,y:421*k),to:CGPoint(x:861*k,y:505*k))
        editor.tool = .number
        try draw(canvas,from:CGPoint(x:965*k,y:570*k),to:.zero)
        try check(editor.history.marks.count == 3 && editor.history.nextNumber == 2,"mouse edits on real surface")
        editor.undo(); editor.redo()
        try await Task.sleep(for:.milliseconds(140))
        try preview(view,"editor")
        window.setContentSize(CGSize(width:850,height:495))
        try await Task.sleep(for:.milliseconds(180))
        try preview(view,"editor-small")
        if #available(macOS 14.4,*), CGPreflightScreenCaptureAccess() {
            let content = try await SCShareableContent.currentProcess
            guard let target = content.windows.first(where:{ Int($0.windowID) == window.windowNumber && $0.owningApplication?.processID == getpid() }) else {
                throw Failure(message:"own window not found")
            }
            let frame = try await ShotCamera.window(target)
            try check(frame.kind == .window && frame.image.width > 500,"ScreenCaptureKit captures only this fixture window")
            if let screen = window.screen,let id = ShotCamera.screenID(screen),let display = content.displays.first(where:{$0.displayID == id}) {
                let safe = SCContentFilter(display:display,including:[target])
                let displayImage = try await ShotCamera.photo(filter:safe,size:screen.frame.size,scale:screen.backingScaleFactor,window:false)
                try check(displayImage.width == Int(screen.frame.width*screen.backingScaleFactor),"display capture restricted to our fixture")
            }
        } else { print("SKIP ScreenCaptureKit permission unavailable") }
        let ocr = try await CaptureOCR().recognize(data:ShotRaster.png(sample))
        try check(ocr.uppercased().contains("STUDIO") || ocr.contains("观察"),"Vision OCR on synthetic image")
        editor.finish()
        for _ in 0..<140 {
            if !editor.exporting { break }
            try await Task.sleep(for:.milliseconds(20))
        }
        guard let result else { throw Failure(message:"editor result missing") }
        try check(try ShotRaster.image(result).width == 1320 && editor.window == nil,"finish flattens at source resolution and closes")
        let pins = ShotPins()
        pins.pin(sample,destination:.temporary)
        pins.pin(try ShotRaster.image(result),destination:.library)
        try await Task.sleep(for:.milliseconds(150))
        guard let pin = pins.pins.values.first, let panel = pin.panel, let pinView = panel.contentView else { throw ShotRaster.invalid }
        try check(pins.windows.count == 2 && panel.level == .floating,"two floating pins")
        try preview(pinView,"pin")
        let previous = panel.frame
        pin.resize(pin.zoom*0.75); pin.opacity = 0.68
        try check(panel.frame.width < previous.width && panel.alphaValue < 0.70,"zoom and opacity")
        pin.reset(); pins.toggle()
        try check(pins.windows.allSatisfy { !$0.isVisible },"hide all")
        pins.toggle()
        try check(pins.windows.allSatisfy { $0.isVisible },"restore all")
        pins.closeAll()
        try await Task.sleep(for:.milliseconds(120))
        try check(pins.pins.isEmpty,"pin close releases images")
        let line = Line()
        line.revealed = true
        let bar = NSWindow(contentRect:NSRect(x:30,y:300,width:820,height:Layout.panelHeight),
                           styleMask:.borderless,backing:.buffered,defer:false)
        bar.isReleasedWhenClosed = false
        let dock = NSHostingView(rootView:LineView(line:line))
        dock.sizingOptions = []
        bar.contentView = dock
        bar.orderFrontRegardless()
        try await Task.sleep(for:.milliseconds(140))
        try preview(dock,"bar")
        bar.close()
        let card = try WebsiteCapture.shared.store(result,source:nil,name:"QA.png",origin:origin,allowAutomatic:false)
        try check(WebsiteCapture.shared.records.count == 1,"isolated capture ledger")
        let homeWindow = NSWindow(contentRect:NSRect(x:30,y:300,width:440,height:390),
                                  styleMask:[.titled,.closable],backing:.buffered,defer:false)
        homeWindow.isReleasedWhenClosed = false
        let homeView = NSHostingView(rootView:SimpleLibrary())
        homeView.sizingOptions = []
        homeWindow.contentView = homeView
        homeWindow.orderFrontRegardless()
        try await Task.sleep(for:.milliseconds(165))
        try preview(homeView,"home-small")
        let savedNotes = Notes.shared.records
        Notes.shared.records = (1...6).map { TextNote(title:"草稿 · 观察与记录 \($0)",markdown:"这一张图如何帮助我们记住问题？") }
        try await Task.sleep(for:.milliseconds(120))
        try preview(homeView,"home-mixed")
        Notes.shared.records = savedNotes
        var lost = card
        lost.id = String(repeating:"d",count:64)
        lost.file = WebsiteCapture.directory.appendingPathComponent(lost.id + ".png").path
        WebsiteCapture.shared.records = [card,lost]
        homeWindow.setContentSize(NSSize(width:600,height:535))
        try await Task.sleep(for:.milliseconds(130))
        try preview(homeView,"home-repair")
        WebsiteCapture.shared.records = []
        try await Task.sleep(for:.milliseconds(110))
        try preview(homeView,"home-empty")
        WebsiteCapture.shared.records = [card]
        homeWindow.close()
        try check(WebsiteCapture.shared.records.count == 1 && WebsiteCapture.shared.records.first?.id == card.id,"no unintended homepage imports")
        try await libraryPreviews(card)
        WebsiteCapture.shared.records = []
        try WebsiteCapture.shared.persist()
        let changing = FileManager.default.temporaryDirectory.appendingPathComponent("reuse.png")
        let initial = try ShotRaster.png(sample)
        try initial.write(to:changing)
        try check(line.hang(changing,quietly:true) != nil,"first capture at fixed path")
        try result.write(to:changing,options:.atomic)
        try check(line.hang(changing,quietly:true) != nil,"replacement at same path makes second card")
        let cards = line.items.filter { !$0.falling }
        try check(cards.count == 2 && cards[0].url != cards[1].url,"different versions use different files")
        try check(try ShotRaster.load(cards[0].url) == initial,"first card still opens original")
        try check(try ShotRaster.load(cards[1].url) == result,"second card opens replacement")
        try check(line.hang(changing,quietly:true) == nil && line.liveCount == 2,"no duplicate after second notification")
        try initial.write(to:changing,options:.atomic)
        let whenOffline = Line()
        try check(whenOffline.liveCount == 2,"restart after source replacement keeps both cards")
        for item in whenOffline.items {
            try check(ShotRaster.digest(try ShotRaster.load(item.url)) == item.recordID,"restored card still opens its own bytes")
        }
        try FileManager.default.removeItem(at:changing)
        line.prune()
        try check(line.liveCount == 2 && line.items.allSatisfy { $0.url != changing },"moving source keeps library card")
        try initial.write(to:changing,options:.atomic)
        _ = line.hang(changing,quietly:true)
        try check(line.liveCount == 2 && WebsiteCapture.shared.records.count == 2,"returning to a previous version reuses card")
        let reopened = Line()
        try check(Set(reopened.items.compactMap(\.recordID)).count == 2,"both card links survive restart")
        WebsiteCapture.shared.records = []
        try WebsiteCapture.shared.persist()
        let s = NSWindow(contentRect:CGRect(x:190,y:120,width:695,height:610),styleMask:[.titled,.closable],backing:.buffered,defer:false)
        s.isReleasedWhenClosed = false
        let settings = NSHostingView(rootView:ShotSettings())
        s.contentView = settings; s.orderFrontRegardless()
        try await Task.sleep(for:.milliseconds(200))
        try preview(settings,"settings")
        let restore = ShotStudio.hideForSelection { s.orderOut(nil) }
        try check(!s.isVisible,"hide only active capture windows")
        restore()
        try check(s.isVisible && !homeWindow.isVisible,"cancel restores previously visible windows only")
        s.close()
        guard let screen = NSScreen.main else { throw ShotRaster.invalid }
        let freeze = ShotSelection.Frozen(screen:screen,image:sample,windows:[])
        let choose = Task { try await ShotSelection().choose([freeze],kind:.area,destination:.temporary,review:false) }
        try await Task.sleep(for:.milliseconds(90))
        guard let overlay = NSApp.windows.first(where:{ $0.isVisible && $0.level == .screenSaver })?.contentView else {
            throw Failure(message:"no selection window")
        }
        let w = overlay.bounds.width, h = overlay.bounds.height
        try draw(overlay,from:CGPoint(x:0.25*w,y:0.25*h),to:CGPoint(x:0.75*w,y:0.75*h))
        let chosen = try await choose.value
        try check(chosen?.image.width == 660 && chosen?.image.height == 380,"region selection of synthetic screen")
        let cancel = Task { try await ShotSelection().choose([freeze],kind:.window,destination:.personal,review:true) }
        try await Task.sleep(for:.milliseconds(90))
        guard let overlayWindow = NSApp.windows.first(where:{ $0.isVisible && $0.level == .screenSaver }) else { throw ShotRaster.invalid }
        overlayWindow.cancelOperation(nil)
        try check(try await cancel.value == nil,"cancel returns no bitmap")
        try check(NSApp.windows.allSatisfy { $0.level != .screenSaver || !$0.isVisible },"all overlays dismissed")
        try check(WebsiteCapture.shared.records.isEmpty,"no unintended records")
    }
}
