import AppKit
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// A capture has exactly one destination. Only .library is allowed into the
/// shared ledger (including the old workspace uploader and every retry path).
enum ShotDestination: String, CaseIterable, Identifiable, Codable {
    case library, temporary, personal
    var id: String { rawValue }
    var title: String {
        switch self {
        case .library: "普通截图"
        case .temporary: "临时截图"
        case .personal: "私密截图"
        }
    }
    var symbol: String {
        switch self {
        case .library: "photo.on.rectangle"
        case .temporary: "doc.on.doc"
        case .personal: "lock.fill"
        }
    }
    var detail: String {
        switch self {
        case .library: "保存到资料库，遵循同步设置"
        case .temporary: "只复制，不归档"
        case .personal: "只存本机，不复制、不上传"
        }
    }
    func copies(_ preference: Bool) -> Bool {
        self == .temporary || (self == .library && preference)
    }
}

enum ShotKind: String, CaseIterable, Identifiable, Codable {
    case area, window, display
    var id: String { rawValue }
    var title: String {
        switch self {
        case .area: "区域截图"
        case .window: "窗口截图"
        case .display: "截取当前屏幕"
        }
    }
    var symbol: String {
        switch self {
        case .area: "viewfinder"
        case .window: "macwindow"
        case .display: "display"
        }
    }
}

struct ShotOrigin: Codable, Equatable {
    var kind: ShotKind?
    var app: String?
    var captured: Date
    var edited = false

    var label: String {
        let mode = kind?.title ?? "截图"
        return [mode, app, edited ? "标注版" : nil].compactMap { $0 }.joined(separator: " · ")
    }
    var filename: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return (edited ? "标注 " : "截图 ") + f.string(from: captured) + ".png"
    }
}

enum ShotRaster {
    static let limit = 64 * 1024 * 1024
    static let maxPixels = 80_000_000
    static var invalid: CaptureFailure { CaptureFailure(message: "图片不完整或尺寸过大，请换一张图片") }
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format:"%02x", $0) }.joined()
    }
    static func readable(_ source: CGImageSource) -> Bool {
        guard CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString:Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return false }
        return width > 0 && height > 0 && width <= maxPixels / height
    }
    static func load(_ url: URL) throws -> Data {
        let info = try url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey])
        guard info.isRegularFile == true, let count = info.fileSize, count > 0, count <= limit else { throw invalid }
        let data = try Data(contentsOf:url)
        guard data.count <= limit else { throw invalid }
        return data
    }
    static func image(_ data: Data) throws -> CGImage {
        guard data.count <= limit, let src = CGImageSourceCreateWithData(data as CFData, nil), readable(src) else { throw invalid }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString:Any]
        if (props?[kCGImagePropertyOrientation] as? Int ?? 1) != 1 {
            let size = max(props?[kCGImagePropertyPixelWidth] as? Int ?? 1, props?[kCGImagePropertyPixelHeight] as? Int ?? 1)
            let options: [CFString:Any] = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                                           kCGImageSourceCreateThumbnailWithTransform:true,
                                           kCGImageSourceThumbnailMaxPixelSize:size]
            if let image = CGImageSourceCreateThumbnailAtIndex(src,0,options as CFDictionary) { return image }
            throw invalid
        }
        guard let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete else { throw invalid }
        return cg
    }
    static func png(_ image: CGImage) throws -> Data {
        guard image.height > 0, image.width > 0, image.width <= maxPixels / image.height else { throw invalid }
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { throw invalid }
        CGImageDestinationAddImage(out, image, nil)
        guard CGImageDestinationFinalize(out), data.length > 0, data.length <= limit else {
            throw CaptureFailure(message:"截图超过 64 MB，请缩小范围")
        }
        return data as Data
    }

    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .init("public.jpeg"), .init("public.heic"), .init("public.heif"),
        .init("org.webmproject.webp"), .init("com.compuserve.gif"), .tiff
    ]
    /// Do not ask AppKit to synthesise an NSImage from a file promise or icon.
    @MainActor static func clipboardBytes(_ board: NSPasteboard) -> Data? {
        let count = board.changeCount
        guard !ShotClipboard.isRestricted(board), let items = board.pasteboardItems,
              items.count == 1, let item = items.first, !ShotClipboard.representsFile(item.types) else { return nil }
        for type in imageTypes where item.types.contains(type) {
            if let bytes = item.data(forType:type), bytes.count <= limit,
               let source = CGImageSourceCreateWithData(bytes as CFData,nil), readable(source),
               count == board.changeCount { return bytes }
        }
        return nil
    }
}

@MainActor enum ShotClipboard {
    static let marker = NSPasteboard.PasteboardType("com.qiuyiwu.capture.output")
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    static func representsFile(_ types:[NSPasteboard.PasteboardType]) -> Bool {
        types.contains {
            $0 == .fileURL || $0.rawValue == "NSFilenamesPboardType" ||
            $0.rawValue == "com.apple.finder.node" || $0.rawValue.lowercased().contains("promis")
        }
    }
    static func isRestricted(_ board:NSPasteboard) -> Bool {
        guard let items = board.pasteboardItems else { return true }
        return items.contains { !QuotePasteboard.privateTypes.isDisjoint(with:$0.types) }
    }
    static func plainText(_ board:NSPasteboard) -> String? {
        let count = board.changeCount
        guard !isRestricted(board), let items = board.pasteboardItems, items.count == 1,
              let item = items.first, !representsFile(item.types), let text = item.string(forType:.string),
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !text.hasPrefix("file://"), count == board.changeCount else { return nil }
        return text
    }

    static func text(_ value:String, on board:NSPasteboard = .general, localOnly:Bool) -> Bool {
        let item = NSPasteboardItem()
        guard item.setString(value,forType:.string), item.setString("1",forType:marker) else { return false }
        if localOnly {
            item.setString("1",forType:transient)
            board.prepareForNewContents(with:.currentHostOnly)
        } else { board.clearContents() }
        return board.writeObjects([item])
    }
    @discardableResult static func put(_ bytes: Data, on board: NSPasteboard = .general,
                                       temporary: Bool = false, ifUnchanged count: Int? = nil) -> Bool {
        guard !bytes.isEmpty, count == nil || count == board.changeCount else { return false }
        let item = NSPasteboardItem()
        guard item.setData(bytes, forType:.png), item.setString("1", forType:marker) else { return false }
        if temporary { item.setString("1",forType:transient) }
        if temporary { board.prepareForNewContents(with:.currentHostOnly) }
        else { board.clearContents() }
        return board.writeObjects([item])
    }
}

/// No originals for pending redactions ever pass through the screenshot inbox.
/// Store independent local editing data under the existing user-specific app container.
struct ShotStorage {
    let root: URL
    var privateFolder: URL { root.appendingPathComponent("私密截图", isDirectory:true) }
    var layers: URL { root.appendingPathComponent("Layers", isDirectory:true) }
    static let standard = ShotStorage(root: WebsiteCapture.directory.appendingPathComponent("ShotStudio.noindex", isDirectory:true))

    func owns(_ url: URL) -> Bool {
        let literal = url.standardizedFileURL.path
        let nominal = root.standardizedFileURL.path
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let base = root.standardizedFileURL.resolvingSymlinksInPath().path
        return literal == nominal || literal.hasPrefix(nominal + "/") ||
               path == base || path.hasPrefix(base + "/")
    }
    func prepare(_ directory: URL) throws {
        let fm = FileManager.default
        for url in [root,directory] {
            if !fm.fileExists(atPath:url.path) {
                try fm.createDirectory(at:url,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            }
            let v = try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard v.isDirectory == true, v.isSymbolicLink != true else { throw CocoaError(.fileWriteNoPermission) }
            try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:url.path)
        }
    }
    static func create(_ bytes: Data, at target: URL) throws {
        let fm = FileManager.default
        let temp = target.deletingLastPathComponent().appendingPathComponent(".shot-" + UUID().uuidString)
        defer { try? fm.removeItem(at:temp) }
        try bytes.write(to:temp,options:.withoutOverwriting)
        try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:temp.path)
        try fm.moveItem(at:temp,to:target)
    }
    func savePrivate(_ png: Data, origin: ShotOrigin) throws -> URL {
        try prepare(privateFolder)
        let url = privateFolder.appendingPathComponent(String(origin.filename.dropLast(4)) + " " + UUID().uuidString.prefix(8) + ".png")
        try Self.create(png,at:url)
        return url
    }
}

struct ShotResult {
    var url: URL?
    var copied: Bool
    var origin: ShotOrigin
    var destination: ShotDestination
}

/// Split routing before any browseable record, OCR job, upload or animation is created.
@MainActor struct ShotDelivery {
    let storage: ShotStorage
    let board: NSPasteboard
    let archive: (Data, ShotOrigin) throws -> URL
    func deliver(_ png: Data, origin: ShotOrigin, to destination: ShotDestination,
                 copy: Bool, ifUnchanged count: Int? = nil) throws -> ShotResult {
        guard png.starts(with:[137,80,78,71,13,10,26,10]), png.count <= ShotRaster.limit,
              let source = CGImageSourceCreateWithData(png as CFData,nil), ShotRaster.readable(source)
        else { throw ShotRaster.invalid }
        let url: URL?
        switch destination {
        case .temporary: url = nil
        case .personal: url = try storage.savePrivate(png,origin:origin)
        case .library: url = try archive(png,origin)
        }
        let copied = destination.copies(copy) && ShotClipboard.put(png,on:board,temporary:destination == .temporary,ifUnchanged:count)
        if destination == .temporary && !copied { throw CaptureFailure(message:"未能写入剪贴板，请再试一次") }
        return ShotResult(url:url,copied:copied,origin:origin,destination:destination)
    }
}

extension ShotStorage {
    static func isManaged(_ url:URL) -> Bool {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let home = WebsiteCapture.directory.standardizedFileURL.resolvingSymlinksInPath().path
        return path == home || path.hasPrefix(home + "/")
    }
    static func isLocalClipboardFile(_ url:URL) -> Bool {
        let inbox = Inbox.folder.standardizedFileURL.resolvingSymlinksInPath().path
        func inside(_ file:URL) -> Bool {
            file.lastPathComponent.hasPrefix("Clipboard ") &&
            file.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path == inbox
        }
        return inside(url) || inside(url.standardizedFileURL.resolvingSymlinksInPath())
    }
    static func destinationForCopy(of url:URL) -> ShotDestination {
        // Editing or pinning a passively collected clipboard item is not
        // consent to upload a new copy. Joining the library is a separate action.
        standard.owns(url) || isLocalClipboardFile(url) ? .personal : .library
    }
}

extension ShotClipboard {
    static func copySystemFile(_ url:URL) {
        guard ScreenshotWatcher.isScreenCapture(url), !ShotStorage.isManaged(url),
              let created = try? url.resourceValues(forKeys:[.creationDateKey]).creationDate,
              abs(created.timeIntervalSinceNow) < 20 else { return }
        let count = NSPasteboard.general.changeCount
        Task {
            let png = try? await Task.detached(priority:.userInitiated) {
                try ShotRaster.png(ShotRaster.image(ShotRaster.load(url)))
            }.value
            if let png { put(png,ifUnchanged:count) }
        }
    }
}
