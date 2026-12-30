import AppKit
import ScreenCaptureKit

enum ShotGeometry {
    static func rect(_ a:CGPoint,_ b:CGPoint) -> CGRect {
        CGRect(x:min(a.x,b.x),y:min(a.y,b.y),width:abs(a.x-b.x),height:abs(a.y-b.y))
    }

    /// Convert an AppKit local selection to the top-left pixel grid of its
    /// actual display. Mirroring and fractional scaling can round independently.
    static func pixelRect(_ rect:CGRect, display:CGSize, pixels:CGSize) -> CGRect? {
        guard display.width > 0, display.height > 0, pixels.width > 0, pixels.height > 0 else { return nil }
        let r = rect.standardized.intersection(CGRect(origin:.zero,size:display))
        guard !r.isNull, r.width >= 1, r.height >= 1 else { return nil }
        let sx = pixels.width / display.width, sy = pixels.height / display.height
        return CGRect(x:r.minX*sx,y:(display.height-r.maxY)*sy,width:r.width*sx,height:r.height*sy)
            .integral.intersection(CGRect(origin:.zero,size:pixels))
    }

    static func local(_ quartz:CGRect, on screen:CGRect, top:CGFloat) -> CGRect {
        CGRect(x:quartz.minX-screen.minX, y:top-quartz.maxY-screen.minY, width:quartz.width, height:quartz.height)
    }

    static func fit(_ size:CGSize, in bounds:CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let scale = min(bounds.width/size.width,bounds.height/size.height)
        let w = size.width*scale, h = size.height*scale
        return CGRect(x:bounds.midX-w/2,y:bounds.midY-h/2,width:w,height:h)
    }

    static func point(_ p:CGPoint, in rect:CGRect, size:CGSize) -> CGPoint {
        guard !rect.isEmpty else { return .zero }
        return CGPoint(x:max(0,min(size.width,(p.x-rect.minX)/rect.width*size.width)),
                       y:max(0,min(size.height,(p.y-rect.minY)/rect.height*size.height)))
    }
}

struct ShotFrame {
    let image: CGImage
    let kind: ShotKind
    let app: String?
}

@MainActor
enum ShotCamera {
    static func screenID(_ screen:NSScreen) -> CGDirectDisplayID? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    static func photo(filter:SCContentFilter, size:CGSize, scale:CGFloat, window:Bool) async throws -> CGImage {
        let w = Int((size.width*scale).rounded()), h = Int((size.height*scale).rounded())
        guard w > 0, h > 0, w <= ShotRaster.maxPixels/h else { throw ShotRaster.invalid }
        let config = SCStreamConfiguration()
        config.width = w; config.height = h
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = window
        config.scalesToFit = true
        return try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
    }

    static func window(_ window:SCWindow) async throws -> ShotFrame {
        let filter = SCContentFilter(desktopIndependentWindow:window)
        let image = try await photo(filter:filter,size:window.frame.size,scale:max(1,CGFloat(filter.pointPixelScale)),window:true)
        return ShotFrame(image:image,kind:.window,app:window.owningApplication?.applicationName)
    }

    static func freeze(_ kind:ShotKind, destination:ShotDestination, review:Bool,
                       excluding:Set<CGWindowID>) async throws -> ShotFrame? {
        let screens = NSScreen.screens
        guard let primary = screens.first else { throw CaptureFailure(message:"未找到可用的屏幕") }
        let cursor = NSEvent.mouseLocation
        let target = screens.first { $0.frame.contains(cursor) } ?? primary
        let content = try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:true)
        let omit = content.windows.filter { excluding.contains($0.windowID) }
        var frames: [ShotSelection.Frozen] = []
        let onscreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []
        let ordered = onscreen.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        let ranks = Dictionary(ordered.enumerated().map { ($1,$0) },uniquingKeysWith:min)
        let windows = content.windows.filter { $0.isOnScreen && $0.windowLayer == 0 && !$0.frame.isEmpty &&
                                              !excluding.contains($0.windowID) }
            .sorted { ranks[$0.windowID,default:Int.max] < ranks[$1.windowID,default:Int.max] }
        for screen in (kind == .display ? [target] : screens) {
            try Task.checkCancellation()
            guard let id = screenID(screen), let display = content.displays.first(where:{ $0.displayID == id }) else { continue }
            let filter = SCContentFilter(display:display,excludingWindows:omit)
            let image = try await photo(filter:filter,size:screen.frame.size,scale:screen.backingScaleFactor,window:false)
            if kind == .display { return ShotFrame(image:image,kind:.display,app:nil) }
            let choices = windows.compactMap { window -> ShotSelection.Choice? in
                let rect = ShotGeometry.local(window.frame,on:screen.frame,top:primary.frame.maxY)
                guard rect.intersects(CGRect(origin:.zero,size:screen.frame.size)) else { return nil }
                return .init(rect:rect,window:window)
            }
            frames.append(.init(screen:screen,image:image,windows:choices))
        }
        guard !frames.isEmpty else { throw CaptureFailure(message:"没有可截取的屏幕，请检查屏幕录制权限") }
        guard screens == NSScreen.screens else { throw CaptureFailure(message:"显示器布局发生变化，请重新截图") }
        try Task.checkCancellation()
        return try await ShotSelection().choose(frames,kind:kind,destination:destination,review:review)
    }
}

@MainActor
final class ShotSelection:NSObject {
    struct Frozen {
        let screen:NSScreen
        let image:CGImage
        let windows:[Choice]
    }
    struct Choice { let rect:CGRect; let window:SCWindow }
    private final class Panel:NSPanel {
        override var canBecomeKey:Bool { true }
        override var canBecomeMain:Bool { false }
        override func cancelOperation(_ sender:Any?) { (contentView as? Overlay)?.owner?.finish(nil) }
    }
    private var panels:[Panel] = []
    private var resume:CheckedContinuation<Selection?,Never>?
    private var keyMonitor:Any?
    private var observer:NSObjectProtocol?
    private var sleepObserver:NSObjectProtocol?
    private var isWindow = false
    private enum Selection { case area(ShotFrame), window(SCWindow) }

    func choose(_ frames:[Frozen], kind:ShotKind, destination:ShotDestination, review:Bool) async throws -> ShotFrame? {
        let selected: Selection? = await withCheckedContinuation { continuation in
            resume = continuation
            isWindow = kind == .window
            for frame in frames {
                let screen = frame.screen
                let panel = Panel(contentRect:screen.frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                panel.level = .screenSaver
                panel.hidesOnDeactivate = false; panel.hasShadow = false
                panel.isReleasedWhenClosed = false; panel.isMovable = false
                panel.collectionBehavior = [.canJoinAllSpaces,.stationary,.fullScreenAuxiliary,.ignoresCycle]
                panel.acceptsMouseMovedEvents = true
                panel.setFrame(screen.frame,display:false)
                let overlay = Overlay(frame:CGRect(origin:.zero,size:screen.frame.size))
                overlay.owner = self; overlay.frozen = frame
                overlay.caption = destination.title + (review ? " · 先标注" : "")
                panel.contentView = overlay
                panels.append(panel)
                panel.orderFrontRegardless()
                if screen.frame.contains(NSEvent.mouseLocation) { panel.makeKey() }
                panel.makeFirstResponder(overlay)
            }
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
                guard let self else { return event }
                if event.keyCode == 53 { self.finish(nil); return nil }
                if event.keyCode == 49 { if !event.isARepeat { self.toggle() }; return nil }
                return event
            }
            observer = NotificationCenter.default.addObserver(forName:NSApplication.didChangeScreenParametersNotification,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finish(nil) }
            }
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.screensDidSleepNotification,object:nil,queue:.main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finish(nil) }
            }
            refresh()
        }
        switch selected {
        case .window(let window): return try await ShotCamera.window(window)
        case .area(let frame): return frame
        case .none: return nil
        }
    }
    private func refresh() {
        for panel in panels {
            guard let overlay = panel.contentView as? Overlay else { continue }
            overlay.anchor = nil
            overlay.cursor = panel.mouseLocationOutsideOfEventStream
            overlay.needsDisplay = true
        }
    }
    private func toggle() { isWindow.toggle(); refresh() }
    private func finish(_ selected:Selection?) {
        guard let continuation = resume else { return }
        resume = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        panels.forEach { $0.orderOut(nil); $0.close() }
        panels.removeAll()
        continuation.resume(returning:selected)
    }

    private final class Overlay:NSView {
        weak var owner:ShotSelection?
        var frozen:Frozen!
        var caption = ""
        var anchor:CGPoint?
        var cursor:CGPoint = .zero
        override var acceptsFirstResponder:Bool { true }
        override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }
        var windowMode:Bool { owner?.isWindow == true }
        var hover:Choice? { frozen.windows.first { $0.rect.contains(cursor) } }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect:bounds,options:[.activeAlways,.mouseMoved,.mouseEnteredAndExited,.cursorUpdate,.inVisibleRect],owner:self))
        }
        override func cursorUpdate(with event:NSEvent) { NSCursor.crosshair.set() }
        override func mouseEntered(with event:NSEvent) { window?.makeKey(); mouseMoved(with:event) }
        override func mouseExited(with event:NSEvent) { mouseMoved(with:event) }
        override func mouseMoved(with event:NSEvent) {
            cursor = convert(event.locationInWindow,from:nil); needsDisplay = true
        }
        override func mouseDown(with event:NSEvent) {
            mouseMoved(with:event); anchor = cursor
        }
        override func mouseDragged(with event:NSEvent) {
            mouseMoved(with:event)
            cursor = CGPoint(x:max(0,min(cursor.x,bounds.maxX)),y:max(0,min(cursor.y,bounds.maxY)))
        }
        override func rightMouseDown(with event:NSEvent) { owner?.finish(nil) }
        override func mouseUp(with event:NSEvent) {
            mouseDragged(with:event)
            guard let a = anchor else { return }
            anchor = nil
            if windowMode {
                if let choice = hover { owner?.finish(.window(choice.window)) }
                else { NSSound.beep() }
                return
            }
            let r = ShotGeometry.rect(a,cursor)
            guard let pixels = ShotGeometry.pixelRect(r,display:bounds.size,pixels:frozen.image.shotBounds.size),
                  let crop = frozen.image.cropping(to:pixels) else { needsDisplay = true; return }
            let center = CGPoint(x:r.midX,y:r.midY)
            let app = frozen.windows.first(where:{ $0.rect.contains(center) })?.window.owningApplication?.applicationName
            owner?.finish(.area(.init(image:crop,kind:.area,app:app)))
        }
        override func draw(_ dirtyRect:NSRect) {
            guard let ctx = NSGraphicsContext.current?.cgContext, let frozen else { return }
            ctx.draw(frozen.image,in:bounds)
            var selected = CGRect.zero
            if windowMode, bounds.contains(cursor), let choice = hover { selected = choice.rect.intersection(bounds) }
            else if let a = anchor { selected = ShotGeometry.rect(a,cursor).intersection(bounds) }
            let shade = NSBezierPath(rect:bounds)
            if !selected.isEmpty { shade.appendRect(selected); shade.windingRule = .evenOdd }
            NSColor.black.withAlphaComponent(0.43).setFill(); shade.fill()
            if !selected.isEmpty {
                let path = NSBezierPath(rect:selected.insetBy(dx:-0.5,dy:-0.5))
                NSColor.white.setStroke(); path.lineWidth = 1.2; path.stroke()
                if windowMode {
                    NSColor.systemBlue.withAlphaComponent(0.18).setFill(); selected.fill()
                } else {
                    NSColor.white.setFill()
                    for x in [selected.minX,selected.maxX] {
                        for y in [selected.minY,selected.maxY] {
                            NSBezierPath(roundedRect:CGRect(x:x-3,y:y-3,width:6,height:6),xRadius:1,yRadius:1).fill()
                        }
                    }
                }
            }
            let hint = windowMode ? "点选窗口    空格切换区域" : "拖动框选    空格切换窗口"
            if let pixels = ShotGeometry.pixelRect(selected,display:bounds.size,pixels:frozen.image.shotBounds.size), !windowMode {
                pill("\(Int(pixels.width)) × \(Int(pixels.height))",at:CGPoint(x:cursor.x+64,y:cursor.y-29))
            } else {
                pill("\(caption)     \(hint)    Esc 取消",at:CGPoint(x:bounds.midX,y:bounds.maxY-70))
            }
        }
        private func pill(_ str:String,at p:CGPoint) {
            let attr:[NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:13,weight:.medium),.foregroundColor:NSColor.white]
            let s = (str as NSString).size(withAttributes:attr)
            let rect = CGRect(x:min(max(8,p.x-s.width/2-14),bounds.width-s.width-36),
                              y:min(max(8,p.y-s.height/2-9),bounds.height-s.height-26),width:s.width+28,height:s.height+18)
            NSColor(white:0.08,alpha:0.92).setFill()
            NSBezierPath(roundedRect:rect,xRadius:rect.height/2,yRadius:rect.height/2).fill()
            (str as NSString).draw(at:CGPoint(x:rect.minX+14,y:rect.minY+9),withAttributes:attr)
        }
    }
}
