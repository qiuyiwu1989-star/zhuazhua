import AppKit
import SwiftUI
import ImageIO

// As a menu-bar application we have no permanent Edit menu.
private final class LibraryWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            let key = event.charactersIgnoringModifiers?.lowercased()
            if key == "w", attachedSheet == nil { performClose(nil); return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    // SwiftUI presents a sheet in its own NSWindow. Route editing commands to
    // the actual focused editor, including the sheet's native field editor.
    func handleEdit(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command,.shift,.option,.control])
        guard flags == .command || flags == [.command,.shift],
              let key = event.charactersIgnoringModifiers?.lowercased(),
              let focused = NSApp.keyWindow, focused === self || focused.sheetParent === self,
              let editor = focused.firstResponder as? NSTextView else { return false }
        let edits = ["a":"selectAll:", "x":"cut:", "c":"copy:", "v":"paste:", "z":"undo:"]
        if flags.contains(.shift), key != "z" { return false }
        guard let edit = edits[key] else { return false }
        let action = NSSelectorFromString(flags.contains(.shift) ? "redo:" : edit)
        return NSApp.sendAction(action, to:editor.responds(to:action) ? editor : nil, from:focused)
    }
}

@MainActor final class ResearchWindow {
    static let shared = ResearchWindow()
    private var home: LibraryWindow?
    private var desk: LibraryWindow?
    private var editingKeys: Any?

    private init() {
        editingKeys = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in
            let handled = MainActor.assumeIsolated {
                guard let key = NSApp.keyWindow, let w = (key.sheetParent ?? key) as? LibraryWindow else { return false }
                return w.handleEdit(event)
            }
            return handled ? nil : event
        }
    }

    private func makeWindow<V: View>(_ root: V, title: String, autosave: String,
                                     preferred: NSSize, minimum: NSSize) -> LibraryWindow {
        let area = (LinePanel.screenUnderPointer() ?? NSScreen.main)?.visibleFrame ?? NSRect(x:0,y:0,width:1280,height:800)
        let size = NSSize(width:min(preferred.width,area.width-50),height:min(preferred.height,area.height-76))
        let frame = NSRect(x:area.midX-size.width/2,y:area.midY-size.height/2,width:size.width,height:size.height)
        let w = LibraryWindow(contentRect:frame,styleMask:[.titled,.closable,.miniaturizable,.resizable],
                              backing:.buffered,defer:false)
        w.title = title
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.moveToActiveSpace,.fullScreenAuxiliary]
        let host = NSHostingView(rootView:root)
        host.sizingOptions = []
        w.contentView = host
        w.contentMinSize = minimum
        w.setFrameAutosaveName(autosave)
        return w
    }

    func show(highlights: Bool = false, quoteID:String? = nil) {
        present(organizing:false,highlights:highlights,quoteID:quoteID)
    }
    func organize() { present(organizing:true,highlights:false) }

    private func present(organizing: Bool, highlights: Bool, quoteID:String? = nil) {
        NSApp.activate(ignoringOtherApps:true)
        if let pending = [home,desk].compactMap({ $0 }).first(where:{ $0.attachedSheet != nil }) {
            pending.makeKeyAndOrderFront(nil)
            return
        }
        if organizing {
            home?.orderOut(nil)
            if desk == nil {
                desk = makeWindow(ResearchDesk(),title:"爪爪 · 研究资料库",autosave:"ZhuaZhuaResearchWindow",
                                  preferred:NSSize(width:1190,height:776),minimum:NSSize(width:820,height:490))
            }
        } else {
            desk?.orderOut(nil)
            if home == nil {
                home = makeWindow(SimpleLibrary(),title:"爪爪",autosave:"ZhuaZhuaHomeWindow",
                                  preferred:NSSize(width:600,height:535),minimum:NSSize(width:440,height:390))
            }
        }
        guard let window = organizing ? desk : home else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            guard window.isVisible else { return }
            NotificationCenter.default.post(name:organizing ? .researchSearchFocus : .simpleLibraryOpen,
                                            object:nil,userInfo:["highlights":highlights,"quoteID":quoteID ?? ""])
        }
    }
    func hide() { home?.orderOut(nil); desk?.orderOut(nil) }
}

enum DeskStyle {
    static let amber = Color(red: 0.95, green: 0.43, blue: 0.18)
    static let ink = Color(nsColor: NSColor(name: nil, dynamicProvider: { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 1, green: 0.70, blue: 0.50, alpha: 1)
        : NSColor(srgbRed: 0.65, green: 0.255, blue: 0.09, alpha: 1)
    }))
    static let paper = Color(nsColor: .textBackgroundColor)
    static let rail = Color(nsColor: NSColor(name:nil,dynamicProvider: { appearance in
        appearance.bestMatch(from:[.darkAqua,.aqua]) == .darkAqua
        ? NSColor(srgbRed:0.102,green:0.102,blue:0.110,alpha:1)
        : NSColor(srgbRed:0.946,green:0.946,blue:0.935,alpha:1)
    }))
    static let muted = Color.primary.opacity(0.045)
    static let selection = amber.opacity(0.135)
}

extension LibraryItem {
    var symbol: String {
        switch self {
        case .quote(let q): return q.kind == "discussion" ? "sparkles" : "highlighter"
        case .note: return "note.text"
        case .picture: return "photo"
        }
    }
    var tint: Color {
        switch self {
        case .quote(let q): return q.kind == "discussion" ? .purple : DeskStyle.ink
        case .note: return .teal
        case .picture: return .blue
        }
    }
    var contentKind: CaptureScope {
        switch self {
        case .quote: return .highlights
        case .note: return .notes
        case .picture: return .images
        }
    }
    func belongs(_ section: String, starred: Set<String>, topics: [String:Set<String>]) -> Bool {
        switch section {
        case "all": return true
        case "inbox": return topics[id]?.isEmpty ?? true
        case "starred": return starred.contains(id)
        default: return topics[id]?.contains(section) == true
        }
    }
}

struct DeskButton: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.padding(.horizontal,12).frame(height: 32)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(prominent ? DeskStyle.paper : Color.primary)
            .background(prominent ? Color.primary.opacity(0.91) : DeskStyle.muted, in: RoundedRectangle(cornerRadius: 8, style:.continuous))
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.45)
            .contentShape(Rectangle())
    }
}

struct DeskImage: View {
    let path:String
    var pixels = 150
    var digest:String? = nil
    var missingTitle:String? = nil
    @State private var bitmap:NSImage?
    @State private var loadedKey:String?
    @State private var unavailable = false
    private var imageKey:String {
        let info = OriginalAudit.Stamp(path)
        return "\(pixels)|\(path)|\(digest ?? "")|\(info?.node ?? 0)|\(info?.changed ?? 0)|\(info?.changedNS ?? 0)"
    }
    private static let cache: NSCache<NSString,NSImage> = {
        let c = NSCache<NSString,NSImage>()
        c.totalCostLimit = 44 * 1024 * 1024
        c.countLimit = 150
        return c
    }()
    var body: some View {
        let identity = imageKey
        let blocked = digest.flatMap { OriginalAudit.cached(path:path,digest:$0) }.map { $0 != .verified } ?? false
        Group {
            if !blocked, let bitmap, loadedKey == identity { Image(nsImage:bitmap).resizable().scaledToFit() }
            else if blocked || (unavailable && loadedKey == identity) {
                if let missingTitle {
                    VStack(spacing:5) {
                        Label("原图不可用",systemImage:"questionmark.folder")
                            .font(.system(size:13,weight:.medium)).foregroundStyle(DeskStyle.ink)
                        Text(missingTitle).lineLimit(1).truncationMode(.middle).font(.caption)
                        Text("查看记录与找回方式 ›").font(.caption)
                    }.foregroundStyle(.secondary).padding(.horizontal,10)
                        .frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    Image(systemName:"questionmark.folder").foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity,maxHeight:.infinity).accessibilityLabel("原图不可用")
                }
            } else { Image(systemName:"photo").foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity) }
        }
        .task(id:identity) {
            bitmap = nil; unavailable = false; loadedKey = identity
            let key = identity as NSString
            if let image = Self.cache.object(forKey:key) { bitmap = image; return }
            let result = await Task.detached(priority:.userInitiated) { [path,pixels,digest] () -> CGImage? in
                let url = URL(fileURLWithPath:path)
                guard OriginalLocation.regularFile(url), let bytes = try? ShotRaster.load(url),
                      digest == nil || ShotRaster.digest(bytes) == digest,
                      let src = CGImageSourceCreateWithData(bytes as CFData,nil), ShotRaster.readable(src) else { return nil }
                let options = [kCGImageSourceCreateThumbnailFromImageAlways:true,
                               kCGImageSourceThumbnailMaxPixelSize:pixels,
                               kCGImageSourceCreateThumbnailWithTransform:true,
                               kCGImageSourceShouldCacheImmediately:true] as CFDictionary
                return CGImageSourceCreateThumbnailAtIndex(src,0,options)
            }.value
            guard !Task.isCancelled, loadedKey == identity else { return }
            guard let result else { unavailable = true; return }
            let image = NSImage(cgImage:result,size:.zero)
            Self.cache.setObject(image,forKey:key,cost:result.bytesPerRow * result.height)
            bitmap = image
        }
    }
}

struct DeskListRow: View {
    let item: LibraryItem
    let query: String
    let active: Bool
    let starred: Bool
    let picking: Bool
    @State private var hovered = false
    private var secondary: String {
        let text = item.snippet(query)
        guard text != item.title else { return "" }
        return text
    }
    private var dateString: String {
        if Calendar.current.isDateInToday(item.date) { return item.date.formatted(date: .omitted, time: .shortened) }
        if Calendar.current.isDateInYesterday(item.date) { return "昨天" }
        return item.date.formatted(.dateTime.month(.defaultDigits).day())
    }
    var body: some View {
        HStack(spacing: 10) {
            if picking {
                Image(systemName: active ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(active ? DeskStyle.ink : Color.secondary).font(.system(size: 16))
            }
            VStack(alignment:.leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: item.symbol).font(.system(size: 12)).foregroundStyle(item.tint)
                    Text(item.kindName).lineLimit(1)
                    if starred { Image(systemName: "star.fill").foregroundStyle(DeskStyle.ink).font(.system(size: 10)) }
                    Spacer()
                    Text(dateString).lineLimit(1)
                }.font(.system(size: 12)).foregroundStyle(.secondary)
                Text(item.title).font(.system(size: 14, weight: active ? .semibold : .medium))
                    .lineSpacing(3).lineLimit(2).multilineTextAlignment(.leading)
                if !secondary.isEmpty {
                    Text(secondary).font(.system(size: 12)).lineLimit(2).lineSpacing(2)
                        .foregroundStyle(.secondary).multilineTextAlignment(.leading)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            if case .picture(let record) = item {
                DeskImage(path:record.file,digest:record.id).frame(width: 58, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 12)
        .background(active ? DeskStyle.selection : hovered ? DeskStyle.muted : .clear,
                    in: RoundedRectangle(cornerRadius:10,style:.continuous))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}

struct DeskNavRow: View {
    let name: String
    let symbol: String
    let count: Int
    let active: Bool
    @State private var hovered = false
    var body: some View {
        HStack(spacing:9) {
            Image(systemName: symbol).frame(width: 16)
            Text(name).lineLimit(1).help(name)
            Spacer(minLength: 2)
            Text(String(count)).font(.system(size:11)).monospacedDigit().foregroundStyle(.secondary)
        }
        .font(.system(size:13,weight: active ? .semibold : .regular))
        .foregroundStyle(active ? DeskStyle.ink : Color.primary)
        .padding(.horizontal,10).frame(height:35)
        .background(active ? DeskStyle.paper.opacity(0.82) : hovered ? DeskStyle.muted : .clear,
                    in: RoundedRectangle(cornerRadius:8,style:.continuous))
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
    }
}
