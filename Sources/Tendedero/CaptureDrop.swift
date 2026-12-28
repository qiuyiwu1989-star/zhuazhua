import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class CaptureImport: ObservableObject {
    static let shared = CaptureImport()
    static let maxImageBytes = 64 * 1024 * 1024
    @Published private(set) var message: String?
    @Published var isDragging = false
    var onImported: ((URL) -> Void)?
    private var dismissFeedback: Task<Void, Never>?
    private var feedbackRevision = 0

    func report(_ text: String, dismissAfter seconds: Double = 5) {
        dismissFeedback?.cancel()
        feedbackRevision += 1
        message = text
        dismissFeedback = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.message = nil
        }
    }

    private func stage(_ url: URL, name: String? = nil, uploadImmediately: Bool) -> Bool {
        let model = WebsiteCapture.shared
        let count = model.records.count
        guard let id = model.stage(url, name: name),
              let record = model.records.first(where: { $0.id == id }) else {
            report(model.message, dismissAfter: 9)
            return false
        }
        onImported?(URL(fileURLWithPath: record.file))
        report(model.records.count == count ? "已收过这张图片" : "已保存到本机")
        if uploadImmediately {
            if record.vaultSyncedAt != nil && record.vaultError == nil {
                report("这张图片已同步到知行档案")
            } else {
                report("已保存到本机 · 同步中", dismissAfter: 10)
                let revision = feedbackRevision
                VaultSync.shared.enqueue([id], model: model) { [weak self] success in
                    if let self, self.feedbackRevision == revision {
                        self.report(success ? "已同步到知行档案" : "同步待重试 · 已保存到本机", dismissAfter: success ? 5 : 9)
                        if !success && !VaultSync.shared.connected { CaptureSettings.shared.login() }
                    }
                }
            }
        }
        return true
    }

    @discardableResult
    func accept(_ data: Data, name: String = "剪贴板图片", uploadImmediately: Bool = false) -> Bool {
        guard data.count <= Self.maxImageBytes else {
            report("图片超过 64 MB", dismissAfter: 9)
            return false
        }
        let bytes: Data
        let fileExtension: String
        if let format = Self.supportedExtension(CGImageSourceCreateWithData(data as CFData, nil)) {
            bytes = data
            fileExtension = format
        } else if let image = NSImage(data: data), let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff), let png = bitmap.representation(using: .png, properties: [:]),
                  png.count <= Self.maxImageBytes {
            bytes = png
            fileExtension = "png"
        } else {
            report("无法读取图片，请试试 PNG 或 JPEG", dismissAfter: 9)
            return false
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(fileExtension)
        do {
            try bytes.write(to: temporary, options: .atomic)
            defer { try? FileManager.default.removeItem(at: temporary) }
            return stage(temporary, name: name + "." + fileExtension, uploadImmediately: uploadImmediately)
        } catch {
            report("没有保存成功，请重新导入", dismissAfter: 9)
            return false
        }
    }

    static func supportedExtension(_ source: CGImageSource?) -> String? {
        guard let source, CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source) as String? else { return nil }
        return [UTType.png.identifier: "png", UTType.jpeg.identifier: "jpg", UTType.gif.identifier: "gif",
                UTType.webP.identifier: "webp", UTType.tiff.identifier: "tiff"][type]
    }

    @discardableResult
    func file(_ url: URL, allowNotes: Bool = true, uploadImmediately: Bool = false) -> Bool {
        if allowNotes && ["md", "txt", "markdown"].contains(url.pathExtension.lowercased()) {
            Notes.shared.importFile(url)
            return true
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.maxImageBytes else {
            report("无法读取图片，或图片超过 64 MB", dismissAfter: 9)
            return false
        }
        if Self.supportedExtension(CGImageSourceCreateWithURL(url as CFURL, nil)) != nil {
            return stage(url, uploadImmediately: uploadImmediately)
        }
        guard let data = try? Data(contentsOf: url) else {
            report("无法读取这个图片文件", dismissAfter: 9)
            return false
        }
        return accept(data, name: url.deletingPathExtension().lastPathComponent, uploadImmediately: uploadImmediately)
    }

    @discardableResult
    func paste(_ board: NSPasteboard, imagesOnly: Bool = false, uploadImmediately: Bool = false) -> Bool {
        if let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            if uploadImmediately && urls.count != 1 {
                report("双击同步一次处理一张图片")
                return false
            }
            var saved = false
            for url in urls {
                if file(url, allowNotes: !imagesOnly, uploadImmediately: uploadImmediately) { saved = true }
            }
            return saved
        }
        if let png = board.data(forType: .png) { return accept(png, uploadImmediately: uploadImmediately) }
        if let image = NSImage(pasteboard: board), let data = image.tiffRepresentation {
            // TIFF supplied by AppKit is an intermediate representation for the clipboard.
            let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) ?? data
            return accept(png, uploadImmediately: uploadImmediately)
        }
        if !imagesOnly, let text = board.string(forType: .string), !text.isEmpty {
            Notes.shared.create(text)
            return true
        }
        report(imagesOnly ? "剪贴板没有图片，请先复制图片" : "没有可导入的图片或文字")
        return false
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = true
        panel.begin { response in
            if response == .OK { for url in panel.urls { self.file(url) } }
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
        registerForDraggedTypes([.fileURL, .tiff, .png, .URL, .string])
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        CaptureImport.shared.isDragging = true
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { CaptureImport.shared.isDragging = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        CaptureImport.shared.isDragging = false
        return CaptureImport.shared.paste(sender.draggingPasteboard)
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
