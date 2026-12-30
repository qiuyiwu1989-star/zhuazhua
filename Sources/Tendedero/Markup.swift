import AppKit
import SwiftUI

/// Each editor owns a frozen bitmap and a separate undo history. It never writes
/// the input URL, even when invoked by a long press on the collection bar.
@MainActor
final class ShotEditor:NSObject,ObservableObject,NSWindowDelegate {
    let image:CGImage
    let origin:ShotOrigin
    let existing:Bool
    let initialDestination:ShotDestination
    @Published var destination:ShotDestination
    @Published var autoCopy:Bool
    @Published var tool:ShotTool = .arrow
    @Published var ink:ShotInk = .red
    @Published var stroke:CGFloat = 4
    @Published var history:ShotHistory
    @Published var message:String?
    @Published var ocr:String?
    @Published var reading = false
    @Published var exporting = false
    @Published var pendingText = ""
    @Published var textPosition:CGPoint?
    @Published var zoom:CGFloat = 1
    private(set) var window:NSWindow?
    private var monitor:Any?
    private var recognition:Task<Void,Never>?
    private let baseline:[ShotMark]
    var onClose:(() -> Void)?
    var onDone:((Data,CGImage,[ShotMark],ShotOrigin,ShotDestination,Bool) throws -> Void)?

    init(image:CGImage,marks:[ShotMark],origin:ShotOrigin,destination:ShotDestination,existing:Bool,autoCopy:Bool) {
        self.image = image
        self.origin = origin; self.existing = existing
        self.destination = destination; self.initialDestination = destination
        self.autoCopy = autoCopy; self.baseline = marks
        self.history = ShotHistory(marks:marks)
        super.init()
    }
    var title:String {
        if destination == .temporary { return "复制并关闭" }
        if destination == .personal { return "存到本机" }
        return existing ? "保存副本" : "完成"
    }
    var changed:Bool { history.marks != baseline }
    var canUndo:Bool { !history.marks.isEmpty }
    var canRedo:Bool { !history.redo.isEmpty }

    func present() {
        let screen = LinePanel.screenUnderPointer() ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? CGRect(x:0,y:0,width:1300,height:850)
        let w = min(1180, bounds.width-32), h = min(820,bounds.height-50)
        let frame = CGRect(x:bounds.midX-w/2,y:bounds.midY-h/2,width:w,height:h)
        let panel = NSWindow(contentRect:frame,styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        panel.title = existing ? "爪爪 · 标注副本" : "爪爪 · 截图并标注"
        panel.isReleasedWhenClosed = false; panel.isRestorable = false
        panel.collectionBehavior = [.fullScreenAuxiliary,.moveToActiveSpace]
        panel.minSize = CGSize(width:min(850,w),height:min(500,h))
        panel.contentView = NSHostingView(rootView:ShotEditorView(editor:self))
        panel.setFrame(frame,display:true)
        panel.delegate = self
        window = panel
        NSApp.activate(ignoringOtherApps:true); panel.makeKeyAndOrderFront(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
            guard let self, self.window?.isKeyWindow == true, self.window?.attachedSheet == nil,
                  self.textPosition == nil, self.ocr == nil, !self.exporting else { return event }
            let mods = event.modifierFlags.intersection([.command,.shift,.option,.control])
            switch (event.keyCode,mods) {
            case (6,.command): self.undo()
            case (6,[.command,.shift]): self.redo()
            case (1,.command), (36,.command): self.finish()
            case (53,[]): self.window?.performClose(nil)
            case (51,[]): self.undo()
            case (24,.command): self.zoom = min(4,self.zoom+0.5)
            case (27,.command): self.zoom = max(1,self.zoom-0.5)
            case (29,.command): self.zoom = 1
            default: return event
            }
            return nil
        }
    }
    func windowShouldClose(_ sender:NSWindow) -> Bool {
        guard !exporting else { return false }
        guard changed else { return true }
        guard sender.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "放弃这次标注？"
        alert.informativeText = existing ? "原图不会改变。" : "此次截图和标注都还没有保存。"
        alert.addButton(withTitle:"继续编辑")
        alert.addButton(withTitle:"放弃")
        alert.beginSheetModal(for:sender) { response in
            if response == .alertSecondButtonReturn { sender.close() }
        }
        return false
    }
    func windowWillClose(_ notification:Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        recognition?.cancel(); recognition = nil
        window = nil
        onClose?()
        onClose = nil; onDone = nil
    }
    func undo() { guard canUndo else { return }; history.undoLast(); resetFeedback() }
    func redo() { guard canRedo else { return }; history.redoLast(); resetFeedback() }
    func resetFeedback() {
        recognition?.cancel(); recognition = nil
        ocr = nil; reading = false; message = nil
    }
    func add(_ mark:ShotMark) {
        guard !exporting, mark.visible, mark.valid(in:image.shotBounds) else { return }
        guard ShotDrawing.valid(history.marks + [mark],in:image) else {
            message = "标注较多，请先保存副本"; return
        }
        history.add(mark); resetFeedback()
    }
    func insertText() {
        guard let p = textPosition else { return }
        add(.init(tool:.text,ink:ink,weight:stroke,points:[p],text:pendingText))
        textPosition = nil; pendingText = ""
    }
    func finish() {
        guard !exporting, textPosition == nil, let onDone else { return }
        let marks = history.marks
        let dest = destination, copy = autoCopy
        let info = ShotOrigin(kind:origin.kind,app:origin.app,captured:origin.captured,edited:!marks.isEmpty || existing)
        exporting = true
        Task { @MainActor in
            defer { exporting = false }
            do {
                let flat = try ShotDrawing.render(image,marks:marks)
                let png = try await Task.detached(priority:.userInitiated) { try ShotRaster.png(flat) }.value
                try onDone(png,image,marks,info,dest,copy)
                window?.close()
            } catch { message = error.localizedDescription }
        }
    }
    func pin() {
        do {
            let flat = try ShotDrawing.render(image,marks:history.marks)
            ShotPins.shared.pin(flat,destination:destination)
            message = "已贴在桌面上 · 可拖动、滚轮缩放"
        } catch { message = error.localizedDescription }
    }
    func recognize() {
        if ocr != nil { ocr = nil; return }
        guard !reading else { return }
        let marks = history.marks
        reading = true
        recognition = Task { @MainActor in
            do {
                let flat = try ShotDrawing.render(image,marks:marks)
                let png = try await Task.detached(priority:.userInitiated) { try ShotRaster.png(flat) }.value
                try Task.checkCancellation()
                let text = try await CaptureOCR.shared.recognize(data:png)
                guard !Task.isCancelled else { return }
                if text.isEmpty { message = "没有识别到文字" } else { ocr = text }
            } catch { if !Task.isCancelled { message = "识别失败 · " + error.localizedDescription } }
            if !Task.isCancelled { reading = false }
        }
    }
}

private struct ShotEditorView:View {
    @ObservedObject var editor:ShotEditor
    private var hint:String {
        if let message = editor.message { return message }
        if editor.tool == .mosaic { return "马赛克保留色块，敏感内容请用实色遮盖" }
        if editor.tool == .cover { return "拖动实色遮盖，保存时会完全覆盖选区" }
        if editor.tool == .text { return "点一下要添加文字的位置" }
        if editor.tool == .number { return "点击图片依次标号" }
        if editor.destination == .personal { return "只存本机，不自动复制到剪贴板或加入资料库" }
        if editor.destination == .temporary { return "只复制成图，关闭后不留档" }
        return editor.existing ? "只保存副本，原文件和已同步的内容保持不变" : "完成后只归档成图，原图和图层留在本机"
    }
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:6) {
                ForEach(ShotTool.allCases) { tool in
                    Button { editor.tool = tool; editor.message = nil } label: {
                        Image(systemName:tool.icon).font(.system(size:15,weight:.medium)).environment(\.locale,Locale(identifier:"en_US"))
                            .foregroundStyle(editor.tool == tool ? Color.white : Color.primary)
                            .frame(width:32,height:30)
                            .background(editor.tool == tool ? Color.accentColor : Color.clear,in:RoundedRectangle(cornerRadius:7))
                    }.buttonStyle(.plain).help(tool.title).accessibilityLabel(tool.title)
                }
                Divider().frame(height:20).padding(.horizontal,4)
                ForEach(ShotInk.allCases) { ink in
                    Button { editor.ink = ink } label: {
                        Circle().fill(Color(nsColor:ink.color)).frame(width:16,height:16)
                            .overlay(Circle().stroke(.primary.opacity(0.17),lineWidth:1))
                            .padding(3).overlay(Circle().stroke(ink == editor.ink ? Color.primary : .clear,lineWidth:1.5))
                    }.buttonStyle(.plain).disabled(!editor.tool.usesColor).opacity(editor.tool.usesColor ? 1 : 0.35)
                        .accessibilityLabel(ink.rawValue)
                }
                Slider(value:$editor.stroke,in:1...16,step:1).frame(width:78).help("粗细 / 字号")
                Spacer(minLength:5)
                Button(action:editor.undo) { Image(systemName:"arrow.uturn.backward") }.disabled(!editor.canUndo).help("撤销 ⌘Z")
                Button(action:editor.redo) { Image(systemName:"arrow.uturn.forward") }.disabled(!editor.canRedo).help("重做 ⇧⌘Z")
            }.padding(.horizontal,15).frame(height:52)
            Divider()
            ZStack {
                Color(nsColor:NSColor(white:0.115,alpha:1))
                GeometryReader { geo in
                    let size = CGSize(width:max(1,geo.size.width-40),height:max(1,geo.size.height-40))
                    let fit = ShotGeometry.fit(editor.image.shotBounds.size,in:CGRect(origin:.zero,size:size))
                    ScrollView([.horizontal,.vertical]) {
                        ShotCanvas(editor:editor)
                            .frame(width:fit.width*editor.zoom,height:fit.height*editor.zoom)
                            .shadow(color:.black.opacity(0.32),radius:10,x:0,y:4)
                            .padding(20)
                            .frame(minWidth:geo.size.width,minHeight:geo.size.height)
                    }
                }
            }
            HStack(spacing:10) {
                Text(editor.tool.title).fontWeight(.semibold)
                Text(hint).lineLimit(1).help(hint).foregroundStyle(.secondary)
                Spacer()
                Text("\(editor.image.width) × \(editor.image.height)").monospacedDigit().foregroundStyle(.secondary)
                Button { editor.zoom = max(1,editor.zoom-0.5) } label: { Image(systemName:"minus.magnifyingglass") }.disabled(editor.zoom <= 1)
                Button(editor.zoom == 1 ? "适应" : String(format:"%.1f×",editor.zoom)) { editor.zoom = 1 }
                Button { editor.zoom = min(4,editor.zoom+0.5) } label: { Image(systemName:"plus.magnifyingglass") }.disabled(editor.zoom >= 4)
            }.buttonStyle(.plain).font(.callout).padding(.horizontal,16).frame(height:36)
            Divider()
            HStack(spacing:12) {
                if editor.initialDestination == .library {
                    Picker("保存方式",selection:$editor.destination) {
                        ForEach(ShotDestination.allCases) { option in
                            Label(option.title,systemImage:option.symbol).tag(option)
                        }
                    }.labelsHidden().frame(width:134).help(editor.destination.detail)
                } else {
                    Label(editor.destination.title,systemImage:editor.destination.symbol)
                }
                if editor.destination == .library { Toggle("同时复制",isOn:$editor.autoCopy) }
                Spacer(minLength:12)
                Button(action:editor.recognize) {
                    Label(editor.reading ? "正在识别" : "提取文字",systemImage:"text.viewfinder")
                }.disabled(editor.reading)
                    .popover(isPresented:Binding(get:{editor.ocr != nil},set:{ if !$0 { editor.ocr = nil } })) {
                        ShotTextPanel(text:editor.ocr ?? "",localOnly:editor.destination != .library,dismiss:{editor.ocr = nil})
                    }
                Button(action:editor.pin) { Label("贴图",systemImage:"pin") }
                Divider().frame(height:16)
                Button("取消") { editor.window?.performClose(nil) }
                Button(editor.exporting ? "处理中…" : editor.title,action:editor.finish)
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }.controlSize(.large).padding(.horizontal,16).frame(height:60)
        }
        .background(Color(nsColor:.windowBackgroundColor))
        .disabled(editor.exporting)
        .sheet(isPresented:Binding(get:{ editor.textPosition != nil },set:{ if !$0 { editor.textPosition = nil } })) {
            VStack(alignment:.leading,spacing:16) {
                Text("添加文字").font(.headline)
                TextField("输入标注内容",text:$editor.pendingText,axis:.vertical)
                    .lineLimit(1...5).textFieldStyle(.roundedBorder).onSubmit(editor.insertText)
                HStack {
                    Text("字号 \(Int(editor.stroke*5.6)) px").foregroundStyle(.secondary)
                    Spacer()
                    Button("取消") { editor.textPosition = nil; editor.pendingText = "" }.keyboardShortcut(.cancelAction)
                    Button("添加",action:editor.insertText).keyboardShortcut(.defaultAction)
                        .disabled(editor.pendingText.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || editor.pendingText.utf8.count > 4096)
                }
            }.padding(22).frame(width:370)
        }
    }
}

struct ShotTextPanel: View {
    let text:String
    let localOnly:Bool
    let dismiss:() -> Void
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            Label("本机识别结果",systemImage:"text.viewfinder").font(.headline)
            ScrollView {
                Text(text).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)
            }.frame(minHeight:90,maxHeight:300)
            HStack {
                Button("关闭",action:dismiss).keyboardShortcut(.cancelAction)
                Spacer()
                Button("复制全部") {
                    if ShotClipboard.text(text,localOnly:localOnly) { dismiss() }
                    else { NSSound.beep() }
                }.buttonStyle(.borderedProminent)
            }
        }.padding(18).frame(width:360)
    }
}

private struct ShotCanvas:NSViewRepresentable {
    @ObservedObject var editor:ShotEditor
    func makeNSView(context:Context) -> ShotSurface { ShotSurface(editor:editor) }
    func updateNSView(_ view:ShotSurface,context:Context) { view.needsDisplay = true }
}

final class ShotSurface:NSView {
    let editor:ShotEditor
    var draft:ShotMark?
    init(editor:ShotEditor) {
        self.editor = editor
        super.init(frame:.zero)
    }
    required init?(coder:NSCoder) { fatalError() }
    override func resetCursorRects() { addCursorRect(bounds,cursor:.crosshair) }
    private func point(_ event:NSEvent) -> CGPoint {
        ShotGeometry.point(convert(event.locationInWindow,from:nil),in:bounds,size:editor.image.shotBounds.size)
    }
    override func mouseDown(with event:NSEvent) {
        guard !editor.exporting else { return }
        let p = point(event)
        var mark = ShotMark(tool:editor.tool,ink:editor.ink,weight:editor.stroke,points:[p])
        switch editor.tool {
        case .text:
            editor.pendingText = ""; editor.textPosition = p
        case .number:
            mark.text = String(editor.history.nextNumber)
            editor.add(mark)
        default: draft = mark
        }
        needsDisplay = true
    }
    override func mouseDragged(with event:NSEvent) {
        guard let tool = draft?.tool else { return }
        let p = point(event)
        if tool.freehand {
            guard let last = draft?.end, hypot(last.x-p.x,last.y-p.y) > 0.4,
                  (draft?.points.count ?? 0) < 30000 else { return }
            draft?.points.append(p)
        } else if let start = draft?.start { draft?.points = [start,p] }
        needsDisplay = true
    }
    override func mouseUp(with event:NSEvent) {
        mouseDragged(with:event)
        if let mark = draft { editor.add(mark) }
        draft = nil; needsDisplay = true
    }
    override func draw(_ dirtyRect:NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.scaleBy(x:bounds.width/CGFloat(editor.image.width),y:bounds.height/CGFloat(editor.image.height))
        ShotDrawing.draw(editor.image,marks:editor.history.marks + [draft].compactMap { $0 },into:ctx)
        ctx.restoreGState()
    }
}
