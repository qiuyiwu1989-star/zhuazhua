import AppKit
import SwiftUI

@MainActor
final class ShotPins:ObservableObject {
    static let shared = ShotPins()
    @Published private(set) var pins:[UUID:ShotPin] = [:]
    @Published private(set) var hidden = false
    var windows:[NSWindow] { pins.values.compactMap(\.panel) }
    func pin(_ url:URL) {
        do {
            let image = try ShotRaster.image(ShotRaster.load(url))
            pin(image,destination:ShotStorage.standard.owns(url) ? .personal : .library)
        } catch { HighlightUI.shared.notice("无法贴图 · \(error.localizedDescription)") }
    }
    func pin(_ image:CGImage,destination:ShotDestination) {
        if hidden { toggle() }
        let pin = ShotPin(image:image,destination:destination)
        let id = pin.id
        pin.onClose = { [weak self] in
            self?.pins[id] = nil
            if self?.pins.isEmpty == true { self?.hidden = false }
        }
        pins[id] = pin; pin.show(index:pins.count-1)
    }
    func toggle() {
        guard !pins.isEmpty else { return }
        hidden.toggle()
        for panel in windows {
            if hidden { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        }
    }
    func closeAll() { windows.forEach { $0.close() } }
}

final class ShotPinPanel:NSPanel {
    weak var pin:ShotPin?
    override var canBecomeKey:Bool { true }
    override var canBecomeMain:Bool { false }
    override func cancelOperation(_ sender:Any?) { close() }
    override func sendEvent(_ event:NSEvent) {
        if event.type == .scrollWheel, let pin, event.scrollingDeltaY != 0 {
            let d = max(-0.18,min(0.18,event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.005 : 0.09)))
            pin.resize(pin.zoom * (1 + d)); return
        }
        if event.type == .magnify, let pin { pin.resize(pin.zoom * (1+event.magnification)); return }
        if event.type == .keyDown {
            switch event.keyCode {
            case 53: close(); return
            case 24: if let pin { pin.resize(pin.zoom*1.12) }; return
            case 27: if let pin { pin.resize(pin.zoom/1.12) }; return
            case 29: pin?.reset(); return
            case 8 where event.modifierFlags.contains(.command): pin?.copy(); return
            default: break
            }
        }
        super.sendEvent(event)
    }
}

@MainActor
final class ShotPin:NSObject,ObservableObject,Identifiable,NSWindowDelegate {
    let id = UUID()
    let image:CGImage
    let destination:ShotDestination
    var onClose:(() -> Void)?
    @Published var opacity:Double = 1 { didSet { panel?.alphaValue = CGFloat(opacity) } }
    @Published var zoom:CGFloat = 1
    @Published var text:String?
    @Published var reading = false
    private(set) var panel:ShotPinPanel?
    private var recognition:Task<Void,Never>?
    private var initial:CGFloat = 1
    init(image:CGImage,destination:ShotDestination) {
        self.image = image; self.destination = destination
    }
    static func fitted(_ size:CGSize,in frame:CGRect) -> CGFloat {
        min(1,min(frame.width*0.42/size.width,frame.height*0.50/size.height))
    }
    static func size(_ source:CGSize,zoom:CGFloat) -> CGSize {
        CGSize(width:max(116,source.width*zoom),height:max(72,source.height*zoom))
    }
    static func clamp(_ frame:CGRect,in area:CGRect) -> CGRect {
        let w = min(frame.width,area.width), h = min(frame.height,area.height)
        return CGRect(x:min(max(frame.minX,area.minX),area.maxX-w),
                      y:min(max(frame.minY,area.minY),area.maxY-h),width:w,height:h)
    }
    func show(index:Int) {
        guard let screen = LinePanel.screenUnderPointer() ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame
        initial = Self.fitted(image.shotBounds.size,in:bounds)
        zoom = initial
        let size = Self.size(image.shotBounds.size,zoom:zoom)
        let offset = CGFloat(index%8)*24
        let frame = Self.clamp(CGRect(x:bounds.midX-size.width/2+offset,y:bounds.midY-size.height/2-offset,
                                      width:size.width,height:size.height),in:bounds)
        let p = ShotPinPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel,.fullSizeContentView],backing:.buffered,defer:false)
        p.pin = self; p.delegate = self; p.isReleasedWhenClosed = false; p.isRestorable = false
        p.level = .floating
        p.isFloatingPanel = true
        p.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary,.ignoresCycle]
        p.hidesOnDeactivate = false
        p.isMovableByWindowBackground = true
        p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = true
        p.title = "爪爪 · 贴图"
        p.contentView = NSHostingView(rootView:ShotPinView(pin:self))
        p.setFrame(frame,display:true)
        panel = p
        p.orderFrontRegardless()
    }
    func resize(_ scale:CGFloat) {
        guard let p = panel, let screen = p.screen ?? NSScreen.main else { return }
        let bounds = screen.visibleFrame
        let s = image.shotBounds.size
        let limit = min(bounds.width/s.width,bounds.height/s.height)
        zoom = min(limit,max(min(initial,72/max(s.width,s.height)),scale))
        let size = Self.size(s,zoom:zoom)
        let frame = CGRect(x:p.frame.midX-size.width/2,y:p.frame.midY-size.height/2,width:size.width,height:size.height)
        p.setFrame(Self.clamp(frame,in:bounds),display:true)
    }
    func reset() { opacity = 1; resize(initial) }
    func windowWillClose(_ notification:Notification) {
        recognition?.cancel(); recognition = nil
        panel = nil
        onClose?(); onClose = nil
    }
    func copy() {
        guard let png = try? ShotRaster.png(image), ShotClipboard.put(png,temporary:destination != .library) else {
            HighlightUI.shared.notice("未能复制贴图"); return
        }
        HighlightUI.shared.notice("已复制贴图")
    }
    func edit() {
        ShotStudio.shared.open(image,marks:[],origin:ShotOrigin(kind:nil,app:nil,captured:Date(),edited:true),
                               destination:destination,existing:true,autoCopy:ShotPreferences.copy)
    }
    func read() {
        guard !reading else { return }
        reading = true
        recognition = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { reading = false }
            do {
                let image = self.image
                let png = try await Task.detached(priority:.userInitiated) { try ShotRaster.png(image) }.value
                let value = try await CaptureOCR.shared.recognize(data:png)
                guard !Task.isCancelled else { return }
                if value.isEmpty { HighlightUI.shared.notice("没有识别到文字") }
                else { text = value }
            } catch { if !Task.isCancelled { HighlightUI.shared.notice("未能识别文字") } }
        }
    }
}

private struct ShotPinView:View {
    @ObservedObject var pin:ShotPin
    @State private var hover = false
    @State private var options = false
    var body:some View {
        GeometryReader { geo in
            ZStack(alignment:.top) {
                Color.black.opacity(0.84)
                Image(decorative:pin.image,scale:1).resizable().aspectRatio(contentMode:.fit)
                    .frame(width:geo.size.width,height:geo.size.height)
                PinDragSurface()
                if hover || options || pin.text != nil {
                    HStack(spacing:9) {
                        Button { pin.panel?.close() } label: { Image(systemName:"xmark.circle.fill") }.help("关闭贴图 Esc")
                        if geo.size.width >= 214 {
                            Text("\(Int((pin.zoom*100).rounded()))%").monospacedDigit().font(.caption)
                            Button(action:pin.copy) { Image(systemName:"doc.on.doc") }.help("复制图片 ⌘C")
                            Button(action:pin.edit) { Image(systemName:"pencil.tip") }.help("标注副本")
                            Button(action:pin.read) { Image(systemName:pin.reading ? "hourglass" : "text.viewfinder") }.help("提取文字")
                        }
                        Button { options.toggle() } label: { Image(systemName:"slider.horizontal.3") }.help("缩放与透明度")
                            .popover(isPresented:$options) {
                                VStack(alignment:.leading,spacing:12) {
                                    Text("透明度  \(Int(pin.opacity*100))%")
                                    Slider(value:$pin.opacity,in:0.20...1)
                                    HStack {
                                        Button("缩小") { pin.resize(pin.zoom/1.25) }
                                        Button("重置",action:pin.reset)
                                        Button("放大") { pin.resize(pin.zoom*1.25) }
                                    }
                                }.buttonStyle(.bordered).foregroundStyle(.primary).padding().frame(width:260)
                            }
                    }.font(.system(size:14,weight:.medium)).buttonStyle(.plain)
                        .foregroundStyle(.white).padding(.horizontal,12).frame(height:32)
                        .background(.black.opacity(0.77),in:Capsule()).padding(.top,6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius:6))
            .overlay(RoundedRectangle(cornerRadius:6).stroke(.white.opacity(0.28),lineWidth:1).allowsHitTesting(false))
            .onHover { hover = $0 }
            .popover(isPresented:Binding(get:{ pin.text != nil },set:{ if !$0 { pin.text = nil } })) {
                ShotTextPanel(text:pin.text ?? "",localOnly:pin.destination != .library,dismiss:{pin.text = nil})
            }
        }
    }
}

private struct PinDragSurface:NSViewRepresentable {
    func makeNSView(context:Context) -> DragView { DragView() }
    func updateNSView(_ view:DragView,context:Context) {}
    final class DragView:NSView {
        override func acceptsFirstMouse(for event:NSEvent?) -> Bool { true }
        override func mouseDown(with event:NSEvent) {
            guard let panel = window as? ShotPinPanel else { return }
            if event.clickCount > 1 { panel.close() }
            else { panel.makeKeyAndOrderFront(nil); panel.performDrag(with:event) }
        }
        override func rightMouseDown(with event:NSEvent) {
            guard let panel = window as? ShotPinPanel, let pin = panel.pin else { return }
            let menu = NSMenu()
            menu.addItem(ClosureMenuItem("复制图片",handler:pin.copy))
            menu.addItem(ClosureMenuItem("提取文字",handler:pin.read))
            menu.addItem(ClosureMenuItem("标注副本…",handler:pin.edit))
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("恢复大小和透明度",handler:pin.reset))
            menu.addItem(ClosureMenuItem("关闭贴图") { panel.close() })
            NSMenu.popUpContextMenu(menu,with:event,for:self)
        }
    }
}
