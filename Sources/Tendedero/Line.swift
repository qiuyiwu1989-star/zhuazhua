import AppKit
import AVFoundation
import Combine
import os

let log = Logger(subsystem: "app.tendedero.Tendedero", category: "line")

/// One screenshot hanging on the line.
struct Pegged: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    var thumb: NSImage
    var recordID: String?
    func matches(_ record:CaptureRecord) -> Bool {
        if let recordID { return record.id == recordID }
        return record.source == url.path || record.file == url.path
    }
    /// Every photo hangs a little crooked, like on a real line.
    let tilt = Double.random(in: -2.5...2.5)
    var falling = false
    /// Still flying in from where it was captured; the card waits hidden.
    var flying = false
    /// A screen recording rather than a screenshot.
    var isRecording: Bool { Tendedero.isRecording(url) }

    static func == (a: Pegged, b: Pegged) -> Bool {
        a.id == b.id && a.falling == b.falling && a.flying == b.flying && a.thumb === b.thumb
    }
}

/// The line itself: what hangs on it and what you can do with each item.
/// The files never move. The line is only a view onto them.
@MainActor
final class Line: ObservableObject {
    @Published private(set) var items: [Pegged] = []
    @Published private(set) var gust = 0
    @Published var copiedID: UUID?
    @Published var draggingID: UUID?
    @Published var pressedID: UUID?
    /// Whether the line has slid down into view.
    @Published var revealed = false

    /// Card frames in window coordinates, reported by the views. The panel
    /// uses them to only catch clicks over photos and let the rest through.
    var hitRects: [UUID: CGRect] = [:]

    var maxItems = 8
    /// How many photos fit across the screen. With Keep on line set, the
    /// line can hold more, and the rest are reached by scrolling.
    var visibleCount = 8
    /// How far the line is scrolled towards older photos, in points; 0 shows
    /// the newest.
    @Published var scroll: CGFloat = 0

    /// Keep on line, from the menu bar: how many photos the line keeps, or
    /// nil for as many as fit across the screen.
    nonisolated static let keepChoices = [25, 50, 100]
    nonisolated static var keepOnLine: Int? {
        get {
            let n = UserDefaults.standard.integer(forKey: "keepOnLine")
            return keepChoices.contains(n) ? n : nil
        }
        set { UserDefaults.standard.set(newValue ?? 0, forKey: "keepOnLine") }
    }


    var soundOn: Bool {
        get { !UserDefaults.standard.bool(forKey: "soundOff") }
        set { UserDefaults.standard.set(!newValue, forKey: "soundOff") }
    }

    var liveCount: Int { items.filter { !$0.falling }.count }

    private let storeKey = "pegged"

    init() {
        restore()
        scheduleGust()
    }

    // MARK: Hanging and dropping

    @discardableResult
    func hang(_ url: URL, quietly: Bool = false, flying: Bool = false, archived: Bool = false) -> UUID? {
        guard !ShotStorage.standard.owns(url) else { return nil }
        let existing = items.firstIndex { $0.url == url && !$0.falling }
        var recordID: String?
        if !archived && !isRecording(url) && !ShotStorage.isLocalClipboardFile(url) {
            let captures = WebsiteCapture.shared
            let prior = existing.flatMap { index in captures.records.first { items[index].matches($0) } }
            let system = ScreenshotWatcher.isScreenCapture(url)
            let origin: ShotOrigin? = system ? ShotOrigin(kind:nil,app:nil,captured:(try? url.resourceValues(forKeys:[.creationDateKey]).creationDate) ?? Date()) : nil
            let savedID = captures.stage(url,origin:origin)
            recordID = savedID
            if let existing {
                // A screenshot utility can replace the same file repeatedly.
                // Detach the older card from that path before displaying the new one.
                guard savedID != prior?.id || savedID == nil else { return nil }
                if let prior, prior.originalAvailable, prior.file != url.path,
                   !items.contains(where:{ !$0.falling && $0.url.path == prior.file }) {
                    hitRects[items[existing].id] = nil
                    items[existing] = Pegged(url:URL(fileURLWithPath:prior.file),thumb:items[existing].thumb,recordID:prior.id)
                } else {
                    hitRects[items[existing].id] = nil
                    items.remove(at:existing)
                }
                save()
            }
            if let savedID, let record = captures.records.first(where:{ $0.id == savedID }),
               let active = items.firstIndex(where:{ !$0.falling && $0.matches(record) }) {
                // A previously collected image may be delivered again under a new name.
                hitRects[items[active].id] = nil
                let card = items.remove(at:active)
                items.append(card)
                scroll = 0; save()
                if !quietly { CaptureImport.shared.report("已收过这张图片") }
                return nil
            }
            if !quietly, savedID != nil, system, ShotPreferences.copySystem { ShotClipboard.copySystemFile(url) }
            if !quietly {
                CaptureImport.shared.report(savedID != nil ? "已保存到本机" : "未收进图库 · 原文件仍在",
                                            dismissAfter: savedID != nil ? 5 : 9)
            }
        } else if existing != nil { return nil }
        if archived {
            recordID = WebsiteCapture.shared.records.first { $0.file == url.path }?.id
            if let recordID, items.contains(where:{ !$0.falling && $0.recordID == recordID }) { return nil }
        }
        guard let thumb = makeThumbnail(url) else { return nil }
        var item = Pegged(url:url,thumb:thumb,recordID:recordID)
        item.flying = flying
        items.append(item)
        scroll = 0
        // A full line lets the oldest photo fall off the far end. Only one: a
        // line hung on a wider screen keeps its length here instead of losing
        // several photos to a single capture.
        if liveCount > maxItems, let oldest = items.first(where: { !$0.falling }) {
            letGo(oldest.id)
        }
        save()
        if !quietly { play("Tink", volume: 0.35) }
        return item.id
    }

    /// The capture has reached the line: the real card takes over.
    func land(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].flying = false
    }

    /// Called just before a photo starts falling, so the fall can be drawn
    /// over the whole screen.
    var onFall: ((Pegged) -> Void)?

    func drop(_ id: UUID, quietly: Bool = false) {
        guard let i = items.firstIndex(where: { $0.id == id }), !items[i].falling else { return }
        onFall?(items[i])
        items[i].falling = true
        hitRects[id] = nil
        save()
        if !quietly { play("Pop", volume: 0.25) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.items.removeAll { $0.id == id }
        }
    }

    /// "Take everything down": every photo goes the way of its corner cross.
    func clear() {
        takeDown(items.filter { !$0.falling })
    }

    /// The photos hung before (left) or after (right) this one.
    func neighbours(of id: UUID, toTheLeft: Bool) -> [Pegged] {
        let live = items.filter { !$0.falling }
        guard let i = live.firstIndex(where: { $0.id == id }) else { return [] }
        return toTheLeft ? Array(live[..<i]) : Array(live[(i + 1)...])
    }

    /// Takes down everything on one side of a photo. Each one goes the way
    /// of its own corner button: to the Trash from Tendedero's folder, and
    /// only off the line from anywhere else.
    func takeDown(_ id: UUID, toTheLeft: Bool) {
        takeDown(neighbours(of: id, toTheLeft: toTheLeft))
    }

    /// One after another, and only the first makes a sound.
    private func takeDown(_ live: [Pegged]) {
        for (n, item) in live.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(n)) { [weak self] in
                self?.discard(item.id, quietly: n > 0)
            }
        }
    }

    /// Recover the card from its library copy if the original path moves.
    /// Never rebind a card to unrelated bytes that reused its old filename.
    func prune() {
        for item in items where !item.falling && !FileManager.default.fileExists(atPath:item.url.path) {
            if let index = items.firstIndex(where:{ $0.id == item.id }),
               let id = item.recordID, let row = WebsiteCapture.shared.records.first(where:{ $0.id == id }),
               row.originalAvailable, !items.contains(where:{ !$0.falling && $0.url.path == row.file }) {
                hitRects[item.id] = nil
                items[index] = Pegged(url:URL(fileURLWithPath:row.file),thumb:item.thumb,recordID:id)
                save()
            } else { drop(item.id,quietly:true) }
        }
    }

    // MARK: Actions on one photo

    func copy(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let pb = NSPasteboard.general
        let count = pb.changeCount
        if !item.isRecording && ShotStorage.destinationForCopy(of:item.url) != .library {
            guard let png = pngData(item.url), ShotClipboard.put(png,on:pb,temporary:true,ifUnchanged:count)
            else { HighlightUI.shared.notice("复制未完成，原内容仍在收纳栏"); return }
        } else {
            let entry = NSPasteboardItem()
            if !item.isRecording {
                guard let png = pngData(item.url), entry.setData(png,forType:.png),
                      entry.setString("1",forType:ShotClipboard.marker) else {
                    HighlightUI.shared.notice("无法读取原图，未修改剪贴板"); return
                }
            }
            guard entry.setString(item.url.absoluteString,forType:.fileURL), pb.changeCount == count else {
                HighlightUI.shared.notice("剪贴板已变化，请重新复制"); return
            }
            pb.clearContents()
            guard pb.writeObjects([entry]) else { HighlightUI.shared.notice("未能复制，请重试"); return }
        }

        copiedID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.copiedID == id { self?.copiedID = nil }
        }
    }

    func open(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.open(item.url)
    }

    /// Moves the file to the Trash and takes the photo off the line. When a
    /// drag ends on the Dock's Trash, macOS only reports it: deleting the file
    /// is the source app's job, as Finder does.
    @discardableResult
    func trash(_ id: UUID, quietly: Bool = false) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        if ShotStorage.isManaged(item.url) { discard(id,quietly:quietly); return true }
        do {
            try FileManager.default.trashItem(at: item.url, resultingItemURL: nil)
            log.notice("Trashed \(item.url.lastPathComponent, privacy: .public)")
            if soundOn && !quietly { Line.trashSound?.play() }
            drop(id, quietly: true)
            return true
        } catch {
            log.error("Could not trash \(item.url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            if !quietly { NSSound.beep() }
            return false
        }
    }

    private static let trashSound = NSSound(
        contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/dock/drag to trash.aif",
        byReference: true)

    /// Whether the file lives in Tendedero's own folder. Those are discarded
    /// to the Trash, or the folder would fill up with forgotten screenshots.
    /// Files anywhere else, like the Desktop, stay where they are.
    func isInInbox(_ id: UUID) -> Bool {
        guard let item = items.first(where: { $0.id == id }) else { return false }
        return item.url.standardizedFileURL.path.hasPrefix(Inbox.folder.standardizedFileURL.path + "/")
    }

    /// Removing a card only hides it. Collection originals stay on disk.
    func discard(_ id: UUID, quietly: Bool = false) {
        drop(id, quietly: quietly)
    }

    /// Moves along a line that holds more than fit, from a scroll gesture.
    func orderByCollectionDate() {
        let records = WebsiteCapture.shared.records
        var dates: [String: Date] = [:]
        for record in records.reversed() { dates[record.file] = record.created; dates[record.source] = record.created }
        items.sort { (dates[$0.url.path] ?? .distantPast) < (dates[$1.url.path] ?? .distantPast) }
        scroll = 0
        save()
    }

    func scroll(by delta: CGFloat) {
        let most = CGFloat(max(0, items.count - visibleCount)) * Layout.spacing
        let next = min(most, max(0, scroll + delta))
        if next != scroll { scroll = next }
    }

    /// After Keep on line is lowered, the oldest photos past it go the way
    /// of a full line.
    func trim() {
        while liveCount > maxItems, let oldest = items.first(where: { !$0.falling }) {
            letGo(oldest.id)
        }
        scroll = 0
    }

    private func letGo(_ id: UUID) {
        drop(id, quietly: true)
    }

    /// Inbox mode: keep a screenshot by moving it to the Desktop.
    func saveToDesktop(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let target = uniqueURL(in: desktop, for: item.url.lastPathComponent)
        do {
            try FileManager.default.moveItem(at: item.url, to: target)
            drop(id, quietly: true)
        } catch {
            log.error("Could not save to Desktop: \(error.localizedDescription, privacy: .public)")
            NSSound.beep()
        }
    }

    private func uniqueURL(in folder: URL, for name: String) -> URL {
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var candidate = folder.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) \(n)").appendingPathExtension(ext)
            n += 1
        }
        return candidate
    }

    /// Images are edited as copies. Recordings keep the system trimming editor.
    func markup(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if item.isRecording {
            Trim.shared.edit(item.url, size: item.thumb.size)
        } else {
            ShotStudio.shared.edit(item.url)
        }
    }

    /// After editing, the photo on the line shows the new version.
    func reloadThumbnail(for url: URL) {
        guard let i = items.firstIndex(where: { $0.url == url && !$0.falling }),
              let thumb = makeThumbnail(url) else { return }
        items[i].thumb = thumb
    }

    /// Quick Look on this photo, with the rest of the line a key press away.
    func quickLook(_ id: UUID) {
        let live = items.filter { !$0.falling }
        guard let index = live.firstIndex(where: { $0.id == id }) else { return }
        QuickLook.shared.show(live.map(\.url), at: index)
    }

    /// After a change of size, every photo is redrawn sharp at the new one.
    func reloadThumbnails() {
        for i in items.indices where !items[i].falling {
            if let thumb = makeThumbnail(items[i].url) { items[i].thumb = thumb }
        }
    }

    func reveal(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    // MARK: Breeze

    /// Every so often a little wind moves the line. It is the detail that
    /// makes it feel like an object and not a widget.
    private func scheduleGust() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .random(in: 7...16)) { [weak self] in
            guard let self else { return }
            if !self.items.isEmpty && self.draggingID == nil { self.gust += 1 }
            self.scheduleGust()
        }
    }

    // MARK: Persistence

    private func save() {
        let live = items.filter { !$0.falling }
        var links = [String:String]()
        for item in live { links[item.url.path] = item.recordID }
        UserDefaults.standard.set(links,forKey:"peggedRecordIDs")
        UserDefaults.standard.set(live.map(\.url.path),forKey:storeKey)
    }

    /// Everything comes back as it was. This runs before the line knows its
    /// screen, so the capacity is still the default one: hanging through
    /// `hang` would let photos fall off a wide screen's line at every launch.
    private func restore() {
        let paths = UserDefaults.standard.stringArray(forKey: storeKey) ?? []
        let links = UserDefaults.standard.dictionary(forKey:"peggedRecordIDs") as? [String:String] ?? [:]
        let rows = Dictionary(WebsiteCapture.shared.records.map { ($0.id,$0) },uniquingKeysWith:{ first,_ in first })
        for path in paths {
            let record = links[path].flatMap { rows[$0] }
            var url = URL(fileURLWithPath:path)
            if let record, record.file != path, !OriginalLocation.matches(url,digest:record.id) {
                guard record.originalAvailable else { continue }
                url = URL(fileURLWithPath:record.file)
            }
            guard FileManager.default.fileExists(atPath:url.path), !ShotStorage.standard.owns(url),
                  !items.contains(where:{ $0.url == url }), let thumb = makeThumbnail(url) else { continue }
            items.append(Pegged(url:url,thumb:thumb,recordID:record?.id))
        }
    }

    // MARK: Helpers

    private func play(_ name: String, volume: Float) {
        guard soundOn, let sound = NSSound(named: name)?.copy() as? NSSound else { return }
        sound.volume = volume
        sound.play()
    }

    private func pngData(_ url: URL) -> Data? {
        guard let bytes = try? ShotRaster.load(url), let image = try? ShotRaster.image(bytes) else { return nil }
        if bytes.starts(with:[137,80,78,71,13,10,26,10]) { return bytes }
        return try? ShotRaster.png(image)
    }
}

/// Screen recordings, as macOS saves them.
func isRecording(_ url: URL) -> Bool {
    ["mov", "mp4"].contains(url.pathExtension.lowercased())
}

/// The default size covers a card at twice its size in points, as on a
/// Retina screen, and no more: every photo on the line keeps one in memory.
func makeThumbnail(_ url: URL, maxPixels: Int = Int(320 * Layout.size.scale)) -> NSImage? {
    if isRecording(url) { return firstFrame(url, maxPixels: maxPixels) }
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixels,
    ]
    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}

/// A recording shows its first frame.
private func firstFrame(_ url: URL, maxPixels: Int) -> NSImage? {
    let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: maxPixels, height: maxPixels)
    guard let cg = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
}
