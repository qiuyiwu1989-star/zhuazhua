import AppKit
import UniformTypeIdentifiers
@testable import Tendedero

private final class Provider:NSObject, NSFilePromiseProviderDelegate {
    let bytes:Data
    init(_ data:Data) { self.bytes = data }
    func filePromiseProvider(_ filePromiseProvider:NSFilePromiseProvider, fileNameForType fileType:String) -> String { "风景.png" }
    func filePromiseProvider(_ filePromiseProvider:NSFilePromiseProvider, writePromiseTo url:URL, completionHandler:@escaping (Error?) -> Void) {
        do { try bytes.write(to:url); completionHandler(nil) } catch { completionHandler(error) }
    }
}
private final class SourceView:NSView,NSDraggingSource {
    var provider:NSFilePromiseProvider!
    override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }
    func draggingSession(_ session:NSDraggingSession,sourceOperationMaskFor context:NSDraggingContext) -> NSDragOperation {
        return context == .withinApplication ? .copy : []
    }
    override func mouseDown(with event:NSEvent) {
        let item = NSDraggingItem(pasteboardWriter:provider)
        item.setDraggingFrame(NSRect(x:30,y:20,width:40,height:40),contents:NSImage(systemSymbolName:"photo",accessibilityDescription:nil))
        let session = beginDraggingSession(with:[item],event:event,source:self)
        let pasteboard = session.draggingPasteboard
        DispatchQueue.main.asyncAfter(deadline:.now()+0.27) {
            guard CaptureImport.shared.drop(pasteboard) else { print("FAIL transfer was rejected"); exit(1) }
        }
    }
}
@main @MainActor
struct Probe {
    static func main() {
        setbuf(stdout,nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        DispatchQueue.main.asyncAfter(deadline:.now() + 24) { print("watchdog"); exit(2) }
        Task { @MainActor in
            do { try await run(); exit(0) } catch { print("FAIL",error); exit(1) }
        }
        app.run()
    }
    static func run() async throws {
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], WebsiteCapture.directory.path.hasPrefix(home+"/") else { exit(2) }
        _ = NSApplication.shared
        let window = NSWindow(contentRect:NSRect(x:130,y:170,width:480,height:140),styleMask:[.titled],backing:.buffered,defer:false)
        window.title = "爪爪 · 测试接收"
        window.isReleasedWhenClosed = false
        let source = SourceView(frame:NSRect(x:0,y:0,width:160,height:140))
        let target = DropView(frame:NSRect(x:160,y:0,width:320,height:140))
        window.contentView?.addSubview(source)
        window.contentView?.addSubview(target)
        window.orderFrontRegardless()
        window.makeKey()
        defer { window.close() }
        let context = ShotDrawing.context(width:144,height:100)!
        context.setFillColor(CGColor(red:0.1,green:0.4,blue:0.2,alpha:1))
        context.fill(CGRect(x:0,y:0,width:144,height:100))
        let png = try ShotRaster.png(context.makeImage()!)
        let delegate = Provider(png)
        let provider = NSFilePromiseProvider(fileType:UTType.png.identifier,delegate:delegate)
        source.provider = provider
        guard WebsiteCapture.shared.records.isEmpty, !WebsiteCapture.shared.automatic,
              !VaultSync.shared.automatic else { exit(2) }
        // Events only enter this NSApplication. No global mouse or pasteboard access.
        for (i,type) in [NSEvent.EventType.leftMouseDown,.leftMouseDragged,.leftMouseDragged,.leftMouseDragged,.leftMouseUp].enumerated() {
            DispatchQueue.main.asyncAfter(deadline:.now()+Double(i+1)*0.20) {
                let pt = CGPoint(x:50 + i*80,y:60)
                let evt = NSEvent.mouseEvent(with:type,location:pt,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,eventNumber:i+1,clickCount:1,pressure:1)!
                if i == 0 { source.mouseDown(with:evt) }
                else { NSApp.postEvent(evt,atStart:false) }
            }
        }
        for _ in 0..<160 where WebsiteCapture.shared.records.isEmpty { try await Task.sleep(for:.milliseconds(50)) }
        guard WebsiteCapture.shared.records.count == 1, let row = WebsiteCapture.shared.records.first,
              try row.verifiedImage() == png, row.source == row.file,
              try !FileManager.default.contentsOfDirectory(atPath:WebsiteCapture.directory.path)
                    .contains(where:{ $0.hasPrefix(".incoming-") }) else {
            print("FAIL the promised bytes or staging cleanup did not match")
            exit(1)
        }
        print("PASS AppKit delivered the promised original without leaving a staging path")
    }
}
