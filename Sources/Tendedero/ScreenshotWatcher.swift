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
    private struct FileStamp: Equatable {
        let inode: UInt64
        let created: Date
        let modified: Date
        let size: Int64

        init?(_ url:URL) {
            var info = stat()
            guard lstat(url.path,&info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            inode = info.st_ino
            size = info.st_size
            created = Self.date(info.st_birthtimespec)
            modified = Self.date(info.st_mtimespec)
        }
        private static func date(_ t:timespec) -> Date {
            Date(timeIntervalSince1970:Double(t.tv_sec) + Double(t.tv_nsec) / 1_000_000_000)
        }
    }
    private var known: [String:FileStamp]?
    private var attempts = [String:Int]()
    private var generation = 0
    private var reconnect:DispatchWorkItem?
    private var reconnectDelay:Double = 0.5
    private var reconnecting = false
    private var lastScan = Date()
    private let onAvailability:(Bool)->Void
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

    private static let imageExtensions = Set(OriginalLocation.extensions)

    static let desktop = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")

    /// Watches the folder macOS saves screenshots to, or a given folder.
    /// `anyImage` takes every new image even on the Desktop, for a folder
    /// the user chose to watch.
    init(folder: URL? = nil, anyImage: Bool = false, onAvailability:@escaping (Bool)->Void = {_ in},
         onNew: @escaping (URL) -> Void, onChange: @escaping () -> Void) {
        self.onAvailability = onAvailability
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
        reconnect?.cancel(); reconnect = nil
        let run = generation
        starting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let fd = open(self.folder.path, O_EVTONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            DispatchQueue.main.async {
                guard self.generation == run else { if fd >= 0 { close(fd) }; return }
                self.watch(fd)
            }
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
        guard fd >= 0 else { scheduleReconnect(); return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete, .revoke], queue: .main)
        let run = generation
        src.setEventHandler { [weak self] in
            guard let self, self.generation == run, let current = self.source else { return }
            if !current.data.intersection([.rename,.delete,.revoke]).isEmpty {
                self.scheduleReconnect()
            } else { self.scheduleScan() }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
        refresh()
    }

    private func scheduleReconnect() {
        guard !stopped else { return }
        generation += 1
        reconnecting = true
        source?.cancel(); source = nil
        pending?.cancel(); pending = nil
        starting = false; listing = false; missed = false
        reconnect?.cancel()
        onAvailability(false)
        let run = generation
        let task = DispatchWorkItem { [weak self] in
            guard let self, self.generation == run, !self.stopped else { return }
            self.start()
        }
        reconnect = task
        DispatchQueue.main.asyncAfter(deadline:.now()+reconnectDelay,execute:task)
        reconnectDelay = min(30,reconnectDelay * 2)
    }

    /// Safe to call while `start()` or a listing is still pending: the file
    /// descriptor is closed as soon as it arrives, and a listing that lands
    /// afterwards is dropped.
    func stop() {
        stopped = true
        generation += 1
        starting = false; listing = false
        reconnect?.cancel(); reconnect = nil
        reconnecting = true
        lastScan = Date()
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
        let run = generation
        let prior = known
        let scanned = Date()
        let since = reconnecting ? lastScan : launchDate
        let firstListing = prior == nil || reconnecting
        DispatchQueue.global(qos:.userInitiated).async { [weak self] in
            guard let self else { return }
            // An unreadable directory is not an empty directory. Replaying
            // every old image after a transient error would leak old captures.
            guard let files = self.listFolder() else {
                DispatchQueue.main.async {
                    if self.generation == run { self.scheduleReconnect() }
                }
                return
            }
            var current = [String:FileStamp]()
            var ready:[URL] = [], incomplete:Set<String> = []
            for (url,stamp) in files {
                current[url.path] = stamp
                // Never replay a backup on initial mount or after a replacement
                // directory appears. Catch images created while disconnected.
                if firstListing && stamp.created < since { continue }
                if let previous = prior?[url.path] {
                    if previous == stamp { continue }
                    // Touching or editing a historical file in place isn't a new capture.
                    if previous.inode == stamp.inode && previous.created < since { continue }
                }
                guard self.isCandidate(url) else { continue }
                if isRecording(url) || Self.completeImage(url) { ready.append(url) }
                else { incomplete.insert(url.path) }
            }
            let listed = current, loaded = ready, waiting = incomplete
            DispatchQueue.main.async {
                guard self.generation == run else { return }
                self.lastScan = scanned
                self.adopt(listed,loaded,waiting)
            }
        }
    }

    /// Never report a listing produced by a retired watcher.
    private func adopt(_ files:[String:FileStamp],_ ready:[URL],_ waiting:Set<String>) {
        listing = false
        guard !stopped else { return }
        let first = known == nil
        if first || reconnecting { onAvailability(true) }
        reconnectDelay = 0.5
        reconnecting = false
        var next = files
        attempts = attempts.filter { waiting.contains($0.key) }
        for path in waiting {
            let n = attempts[path,default:0]+1
            attempts[path] = n
            if n <= 15 { next[path] = nil }
            else { attempts[path] = nil }
        }
        known = next
        for url in ready {
            guard FileStamp(url) == next[url.path] else {
                known?[url.path] = nil
                missed = true
                continue
            }
            onNew(url)
        }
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
    private func listFolder() -> [(URL,FileStamp)]? {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at:folder,includingPropertiesForKeys:[],options:[.skipsHiddenFiles]) else { return nil }
        return urls.compactMap { url -> (URL,FileStamp)? in
            guard Self.imageExtensions.contains(url.pathExtension.lowercased()) || acceptsRecordings && isRecording(url),
                  let stamp = FileStamp(url) else { return nil }
            return (url,stamp)
        }.sorted { $0.1.created < $1.1.created }
    }

    private func isCandidate(_ url: URL) -> Bool {
        guard !ShotStorage.isManaged(url), !OriginalRecovery.excluded(url) else { return false }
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
