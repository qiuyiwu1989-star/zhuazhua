import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CaptureImport: ObservableObject {
    static let shared = CaptureImport(model:.shared,vault:.shared,notes:.shared)
    private let model:WebsiteCapture
    private let vault:VaultSync
    private let notes:Notes
    init(model:WebsiteCapture,vault:VaultSync,notes:Notes) {
        self.model = model; self.vault = vault; self.notes = notes
    }
    static let maxImageBytes = 64 * 1024 * 1024
    @Published private(set) var message: String?
    @Published var isDragging = false
    var onImported: ((URL) -> Void)?
    private var dismissFeedback: Task<Void, Never>?
    private var feedbackRevision = 0
    private var incoming:[UUID:PromisedImages] = [:]

    func report(_ text: String, dismissAfter seconds: Double = 5) {
        dismissFeedback?.cancel()
        feedbackRevision += 1
        message = text
        dismissFeedback = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.message = nil
        }
    }

    private func stored(_ record:CaptureRecord, duplicate:Bool, uploadImmediately:Bool) {
        onImported?(URL(fileURLWithPath:record.file))
        let status = vault.description(for:record)
        guard uploadImmediately else {
            report(duplicate ? "已收过这张图片 · " + status : "已存本机" + (vault.automatic ? " · 等待同步" : ""))
            return
        }
        if record.remoteConflict != nil {
            report("两端版本不同，请在同步设置中核对",dismissAfter:9)
            return
        }
        if !record.requiresSync { report(status); return }
        guard vault.connected else {
            report("已存本机 · 请先登录或验证连接",dismissAfter:9)
            if model === WebsiteCapture.shared { CaptureSettings.shared.showSync() }
            return
        }
        report("已存本机 · 正在同步",dismissAfter:10)
        let revision = feedbackRevision
        vault.enqueue([record.id],model:model) { [weak self] success in
            guard let self, self.feedbackRevision == revision else { return }
            let latest = self.model.records.first { $0.id == record.id } ?? record
            self.report(success ? "已同步到知行档案" : self.vault.description(for:latest),dismissAfter:success ? 5 : 9)
        }
    }

    @discardableResult
    func accept(_ data: Data, name: String = "剪贴板图片", uploadImmediately: Bool = false,
                source: URL? = nil) -> Bool {
        guard data.count <= Self.maxImageBytes else { report("图片超过 64 MB",dismissAfter:9); return false }
        guard let image = try? ShotRaster.image(data) else {
            report("图片不完整或无法读取，请先下载原图",dismissAfter:9)
            return false
        }
        do {
            let format = Self.supportedExtension(CGImageSourceCreateWithData(data as CFData,nil))
            let bytes = try format == nil ? ShotRaster.png(image) : data
            let ext = format ?? "png"
            let title = source.flatMap { file -> String? in
                guard let format, UTType(filenameExtension:file.pathExtension) == UTType(filenameExtension:format) else { return nil }
                return file.lastPathComponent
            } ?? (name + "." + ext)
            let count = model.records.count
            let row = try model.store(bytes,source:source,name:title,origin:nil,allowAutomatic:true)
            stored(row,duplicate:count == model.records.count,uploadImmediately:uploadImmediately)
            return true
        } catch {
            report("本机保存失败 · " + error.localizedDescription,dismissAfter:9)
            return false
        }
    }

    static func supportedExtension(_ source: CGImageSource?) -> String? {
        guard let source, ShotRaster.readable(source),
              let type = CGImageSourceGetType(source) as String? else { return nil }
        return [UTType.png.identifier: "png", UTType.jpeg.identifier: "jpg", UTType.gif.identifier: "gif",
                UTType.webP.identifier: "webp", UTType.tiff.identifier: "tiff"][type]
    }

    @discardableResult
    func file(_ url: URL, allowNotes: Bool = true, uploadImmediately: Bool = false) -> Bool {
        guard url.isFileURL else { report("请先将原图下载到本机"); return false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard !OriginalRecovery.excluded(url) else { report("这项内容仅保存在本机"); return false }
        if allowNotes && ["md","txt","markdown"].contains(url.pathExtension.lowercased()) {
            let saved = notes.importFile(url)
            report(saved ? "笔记已存本机" : notes.message)
            return saved
        }
        guard OriginalRecovery.safeFile(url), let data = try? ShotRaster.load(url) else {
            report("没有可读取的原图，请先下载到本机并确认不超过 64 MB",dismissAfter:9)
            return false
        }
        return accept(data,name:url.deletingPathExtension().lastPathComponent,uploadImmediately:uploadImmediately,source:url)
    }

    @discardableResult
    func files(_ urls:[URL],allowNotes:Bool = true, uploadImmediately:Bool = false) -> Bool {
        if uploadImmediately && urls.count != 1 {
            report("双击同步一次处理一张图片")
            return false
        }
        let before = model.records.count + notes.records.count
        var accepted = 0
        for url in urls {
            if autoreleasepool(invoking:{ file(url,allowNotes:allowNotes,uploadImmediately:uploadImmediately) }) {
                accepted += 1
            }
        }
        if urls.count > 1 {
            let new = max(0,min(accepted,model.records.count + notes.records.count - before))
            let failed = urls.count - accepted
            let parts = [new > 0 ? "已收下 \(new) 项" : "", accepted > new ? "\(accepted - new) 项已存在" : "",
                         failed > 0 ? "\(failed) 项未导入" : ""].filter { !$0.isEmpty }
            report(parts.joined(separator:" · "),dismissAfter:failed > 0 ? 9 : 5)
        }
        return accepted > 0
    }

    @discardableResult
    func paste(_ board:NSPasteboard, imagesOnly:Bool = false, uploadImmediately:Bool = false) -> Bool {
        let count = board.changeCount
        guard !ShotClipboard.isRestricted(board) else {
            report("临时和私密内容不会加入同步列表")
            return false
        }
        let items = board.pasteboardItems ?? []
        let types = items.flatMap(\.types)
        if ShotClipboard.representsFile(types) {
            guard let urls = board.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL],
                  !urls.isEmpty, urls.count >= items.count, count == board.changeCount else {
                report("只收到了文件占位信息，请先在访达中下载原图再拖入",dismissAfter:9)
                return false
            }
            return files(urls,allowNotes:!imagesOnly,uploadImmediately:uploadImmediately)
        }
        if let bytes = ShotRaster.clipboardBytes(board), count == board.changeCount {
            return accept(bytes,uploadImmediately:uploadImmediately)
        }
        if !imagesOnly, let text = ShotClipboard.plainText(board) {
            let source = Notes.clipboardSource(board)
            guard count == board.changeCount else { report("剪贴板已变化，请重新粘贴"); return false }
            let saved = notes.create(text,source:source)
            report(saved ? "文字已存本机" : notes.message)
            return saved
        }
        report(imagesOnly ? "请先复制一张图片或选择原图文件" : "没有可导入的图片或文字")
        return false
    }

    func drop(_ board:NSPasteboard) -> Bool {
        let count = board.changeCount
        guard !ShotClipboard.isRestricted(board) else {
            report("临时和私密内容不会加入同步列表")
            return false
        }
        let items = board.pasteboardItems ?? []
        let promises = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        guard !items.isEmpty, items.contains(where:{ item in item.types.contains(where:promises.contains) }) else { return paste(board) }
        let local = items.compactMap { $0.string(forType:.fileURL) }.compactMap { URL(string:$0) }
        if local.count == items.count, local.allSatisfy({ $0.isFileURL && FileManager.default.fileExists(atPath:$0.path) }) {
            guard count == board.changeCount else { report("拖入内容已变化，请重新拖入"); return false }
            return files(local)
        }
        guard !local.contains(where:OriginalRecovery.excluded) else { report("这项内容仅保存在本机"); return false }
        guard let sources = board.readObjects(forClasses:[NSFilePromiseReceiver.self],options:nil) as? [NSFilePromiseReceiver],
              sources.count >= items.count, count == board.changeCount else {
            report("未收到原图，请先存到访达再拖入",dismissAfter:9)
            return false
        }
        return receive(sources)
    }

    @discardableResult
    func receive(_ sources:[PromisedImageSource],timeout:Duration = .seconds(60)) -> Bool {
        guard incoming.count < 4 else { report("正在接收其他图片，请稍后再拖入"); return false }
        let id = UUID()
        do {
            let batch = try PromisedImages(sources:sources,directory:model.storage,timeout:timeout,
                onImage:{ [weak self] bytes,title in
                    self?.accept(bytes,name:title.isEmpty ? "拖入的图片" : title) ?? false
                },onEnd:{ [weak self] accepted,failed in
                    guard let self else { return }
                    self.incoming[id] = nil
                    if failed > 0 {
                        let kept = accepted == 0 ? "" : "已接收 \(accepted) 张 · "
                        self.report(kept + "\(failed) 张未收到有效原图，请先存到访达再拖入",dismissAfter:9)
                    } else if accepted > 1 { self.report("已接收 \(accepted) 张原图，重复图片已合并") }
                })
            incoming[id] = batch
            report("正在接收原图…",dismissAfter:60)
            batch.start()
            return true
        } catch { report(error.localizedDescription,dismissAfter:9); return false }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = true
        panel.begin { response in
            if response == .OK { self.files(panel.urls,allowNotes:false) }
        }
    }
}

struct CaptureDrop: NSViewRepresentable {
    func makeNSView(context: Context) -> DropView { DropView() }
    func updateNSView(_ nsView: DropView, context: Context) {}
}
final class DropView: NSView {
    private static var pendingMenu: DispatchWorkItem?
    override init(frame: NSRect) {
        super.init(frame: frame)
        let promises = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        registerForDraggedTypes([.fileURL,.URL,.string] + ShotRaster.imageTypes + promises)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        CaptureImport.shared.isDragging = true
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { CaptureImport.shared.isDragging = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        CaptureImport.shared.isDragging = false
        return CaptureImport.shared.drop(sender.draggingPasteboard)
    }
    override func mouseDown(with event: NSEvent) {
        Self.pendingMenu?.cancel()
        Self.pendingMenu = nil
        if event.clickCount == 2 {
            CaptureImport.shared.paste(.general, imagesOnly: true, uploadImmediately: true)
            return
        }
        guard event.clickCount <= 1 else { return }
        // Wait for the system double-click interval before opening a tracking menu.
        // Otherwise the first click's menu consumes the second click.
        guard let anchor = window?.contentView else { return }
        let point = anchor.convert(event.locationInWindow, from: nil)
        let work = DispatchWorkItem { [self, anchor] in
            Self.pendingMenu = nil
            self.showMenu(at: point, in: anchor)
        }
        Self.pendingMenu = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }
    private func showMenu(at point: NSPoint, in anchor: NSView) {
        let menu = NSMenu()
        for (title, action) in [("粘贴图片", #selector(pasteImage)), ("选择图片文件…", #selector(chooseImage))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
        }
        menu.addItem(.separator())
        for (title, action) in [("收藏剪贴板文字", #selector(clipQuote)), ("我的划线", #selector(openQuotes)), ("粘贴文字", #selector(pasteText)), ("新建图文笔记", #selector(newNote)), ("导入 Markdown / TXT…", #selector(importText)), ("打开我的笔记", #selector(openNotes))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = self; menu.addItem(item)
        }
        NSApp.activate(ignoringOtherApps: true)
        menu.popUp(positioning: nil, at: point, in: anchor)
    }
    @objc private func clipQuote() { QuoteSelection.shared.captureClipboard(annotate: false) }
    @objc private func openQuotes() { CaptureDrawer.shared.show(highlights: true) }
    @objc private func newNote() { Notes.shared.create() }
    @objc private func pasteText() { Notes.shared.pasteText() }
    @objc private func importText() { Notes.shared.choose() }
    @objc private func openNotes() { Notes.shared.show() }
    @objc private func pasteImage() { CaptureImport.shared.paste(.general, imagesOnly: true) }
    @objc private func chooseImage() { CaptureImport.shared.choose() }
}
