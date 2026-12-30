import Foundation
import ImageIO

/// Watches the folder macOS saves screenshots to and reports new ones.
/// Screenshots from the built-in camera bypass this path completely.
final class ScreenshotWatcher {
    let folder: URL
    /// On the Desktop we only accept real screenshots, tagged by macOS with an
    /// extended attribute. In a dedicated folder, any image counts.
    private let onlyTaggedScreenshots: Bool
    /// Screen recordings carry no tag, so they are only picked up in
    /// Tendedero's own folder, where nothing else is saved.
    private let acceptsRecordings: Bool
    private var known: Set<String>?
    private var attempts = [String:Int]()
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    /// A `start()` that is still waiting on the folder, off the main thread.
    private var starting = false
    /// A folder listing that is still on its way, off the main thread.
    private var listing = false
    /// A capture landed while that listing was in flight.
    private var missed = false
    /// `stop()` arrived while one of the two was still pending.
    private var stopped = false
    private let onNew: (URL) -> Void
    private let onChange: () -> Void

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "gif", "webp"]

    static let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")

    /// Watches the folder macOS saves screenshots to, or a given folder.
    /// `anyImage` takes every new image even on the Desktop, for a folder
    /// the user chose to watch.
    init(folder: URL? = nil, anyImage: Bool = false, onNew: @escaping (URL) -> Void, onChange: @escaping () -> Void) {
        self.onNew = onNew
        self.onChange = onChange
        self.folder = folder ?? Self.screenshotFolder()
        onlyTaggedScreenshots = !anyImage
            && self.folder.standardizedFileURL.path == Self.desktop.standardizedFileURL.path
        acceptsRecordings = self.folder.standardizedFileURL.path == Inbox.folder.standardizedFileURL.path
    }

    static func screenshotFolder() -> URL {
        let fm = FileManager.default
        // Read fresh through cfprefsd: inbox mode changes this value at runtime.
        CFPreferencesAppSynchronize("com.apple.screencapture" as CFString)
        // macOS 27 keeps it in "location-screenshot"; earlier versions in "location".
        let domain = "com.apple.screencapture" as CFString
        let raw = (CFPreferencesCopyAppValue("location-screenshot" as CFString, domain) as? String)
            ?? (CFPreferencesCopyAppValue("location" as CFString, domain) as? String)
        if let raw, !raw.isEmpty {
            let url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue { return url }
        }
        return fm.homeDirectoryForCurrentUser.appendingPathComponent("Desktop", isDirectory: true)
    }

    /// Anything created after the app launched counts as new, even if it
    /// landed before the watcher was ready (macOS may be asking for Desktop
    /// access at that moment).
    private let launchDate = Date()

    /// The folder is opened off the main thread, because `open()` blocks while
    /// macOS asks whether Tendedero may look inside it. On the Desktop that is
    /// the consent prompt, and it waits for an answer. Asking from
    /// `applicationDidFinishLaunching` meant the app had not finished launching
    /// while that was pending: no status item appeared, and the signal sources
    /// that put the screenshot settings back never ran.
    func start() {
        stopped = false
        guard source == nil, !starting else { return }
        starting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let fd = open(self.folder.path, O_EVTONLY)
            DispatchQueue.main.async { self.watch(fd) }
        }
    }

    /// Starts watching, then reads the folder. The watcher is live before the
    /// listing begins, so a capture that lands in between is not lost.
    private func watch(_ fd: Int32) {
        starting = false
        guard !stopped else {
            if fd >= 0 { close(fd) }
            return
        }
        guard fd >= 0 else {
            NSLog("Tendedero: cannot watch \(folder.path)")
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in self?.scheduleScan() }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
        refresh()
    }

    /// Safe to call while `start()` or a listing is still pending: the file
    /// descriptor is closed as soon as it arrives, and a listing that lands
    /// afterwards is dropped.
    func stop() {
        stopped = true
        missed = false
        pending?.cancel()
        pending = nil
        source?.cancel()
        source = nil
    }

    private func scheduleScan() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        pending = work
        // macOS writes a hidden temp file and renames it; give it a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Reads the folder off the main thread. Sorting by creation date and
    /// reading it back costs one filesystem call per file, and this folder can
    /// be the Desktop, so none of it belongs on the main thread.
    private func refresh() {
        guard !listing else {
            missed = true
            return
        }
        guard !stopped else { return }
        listing = true
        let prior = known
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            guard let self else { return }
            // An unreadable directory is not an empty directory. Replaying
            // every old image after a transient error would leak old captures.
            guard let files = self.listFolder() else {
                DispatchQueue.main.async {
                    self.listing = false
                    if !self.stopped && self.missed { self.missed = false; self.refresh() }
                }
                return
            }
            let base = prior ?? Set(files.filter { self.creationDate($0) < self.launchDate }.map(\.path))
            let candidates = files.filter { !base.contains($0.path) && self.isCandidate($0) }
            var ready:[URL] = [], incomplete:Set<String> = []
            for url in candidates {
                if isRecording(url) || Self.completeImage(url) { ready.append(url) }
                else { incomplete.insert(url.path) }
            }
            let loaded = ready, waiting = incomplete
            DispatchQueue.main.async { self.adopt(files, loaded, waiting) }
        }
    }

    /// Takes a finished listing, reports what is new, then runs the listing
    /// that was asked for while this one was in flight.
    private func adopt(_ files:[URL],_ ready:[URL],_ waiting:Set<String>) {
        listing = false
        guard !stopped else { return }
        let first = known == nil
        var next = Set(files.map(\.path))
        attempts = attempts.filter { waiting.contains($0.key) }
        for path in waiting {
            let n = attempts[path,default:0]+1
            attempts[path] = n
            if n <= 15 { next.remove(path) }
            else { attempts[path] = nil }
        }
        known = next
        for url in ready { onNew(url) }
        if !first { onChange() }
        if missed {
            missed = false
            refresh()
        } else if !attempts.isEmpty {
            // Folder notifications are not guaranteed when a writer appends
            // the remainder of an existing file.
            let task = DispatchWorkItem { [weak self] in self?.refresh() }
            pending?.cancel(); pending = task
            DispatchQueue.main.asyncAfter(deadline:.now()+0.4,execute:task)
        }
    }
    static func completeImage(_ url:URL) -> Bool {
        guard let size = try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize, size > 0,
              size <= ShotRaster.limit, let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              ShotRaster.readable(source) else { return false }
        return CGImageSourceGetStatusAtIndex(source,0) == .statusComplete
    }
    private func listFolder() -> [URL]? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at:folder,includingPropertiesForKeys:[.creationDateKey],options:[.skipsHiddenFiles]) else { return nil }
        return urls.sorted { creationDate($0) < creationDate($1) }
    }

    private func creationDate(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    private func isCandidate(_ url: URL) -> Bool {
        guard !ShotStorage.isManaged(url), !ShotStorage.isLocalClipboardFile(url) else { return false }
        if isRecording(url) { return acceptsRecordings }
        guard Self.imageExtensions.contains(url.pathExtension.lowercased()) else { return false }
        return onlyTaggedScreenshots ? Self.isScreenCapture(url) : true
    }

    static func isScreenCapture(_ url: URL) -> Bool {
        url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return getxattr(path, "com.apple.metadata:kMDItemIsScreenCapture", nil, 0, 0, 0) >= 0
        }
    }
}
