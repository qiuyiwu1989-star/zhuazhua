import Darwin
import Foundation

/// Keep file checks out of SwiftUI and the network loop. Never trust a cached
/// result after a file is replaced, truncated or edited. Uploaders always hash
/// the actual bytes again regardless of this display cache.
enum OriginalAudit {
    struct Stamp:Hashable {
        let device:Int32
        let node:UInt64
        let size:Int64
        let modified:Int
        let changed:Int
        let modifiedNS:Int
        let changedNS:Int

        init?(_ path:String,allowEmpty:Bool = false) {
            var info = stat()
            guard lstat(path,&info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  (allowEmpty || info.st_size > 0), info.st_size <= ShotRaster.limit else { return nil }
            device = info.st_dev
            node = info.st_ino
            size = info.st_size
            modified = info.st_mtimespec.tv_sec
            changed = info.st_ctimespec.tv_sec
            modifiedNS = info.st_mtimespec.tv_nsec
            changedNS = info.st_ctimespec.tv_nsec
        }
    }
    enum Status:String,Equatable { case verified, missing, changed, unreadable }
    struct Report:Equatable {
        var verified = 0
        var missing = 0
        var changed = 0
        var unreadable = 0
        var count:Int { verified + missing + changed + unreadable }
        var summary:String {
            var parts = ["已核对 \(count) 张","一致 \(verified) 张"]
            if missing > 0 { parts.append("缺失 \(missing) 张") }
            if changed > 0 { parts.append("内容不同 \(changed) 张") }
            if unreadable > 0 { parts.append("无法读取 \(unreadable) 张") }
            return parts.joined(separator:" · ")
        }
    }

    private struct Entry {
        let stamp:Stamp
        let status:Status
        let digest:String
    }
    private static let lock = NSLock()
    private static var entries:[String:Entry] = [:]

    static func cached(_ record:CaptureRecord) -> Status? {
        cached(path:record.file,digest:record.id)
    }

    static func cached(path:String,digest:String) -> Status? {
        guard let item = lock.withLock({ entries[path] }), item.digest == digest,
              Stamp(path) == item.stamp else { return nil }
        return item.status
    }
    static func inspect(_ row:CaptureRecord, directory:URL, force:Bool = false) -> Status {
        guard row.belongs(to:directory) else { return .unreadable }
        return inspect(path:row.file,digest:row.id,force:force)
    }
    private static func inspect(path:String,digest:String,force:Bool) -> Status {
        if !force, let status = cached(path:path,digest:digest) { return status }
        guard let stamp = Stamp(path) else {
            var item = stat()
            return lstat(path,&item) != 0 && errno == ENOENT ? .missing : .unreadable
        }
        let url = URL(fileURLWithPath:path)
        let status:Status = autoreleasepool {
            guard let bytes = try? ShotRaster.load(url) else { return .unreadable }
            guard ShotRaster.digest(bytes) == digest else { return .changed }
            return (try? ShotRaster.image(bytes)) != nil ? .verified : .unreadable
        }
        guard stamp == Stamp(path) else { return .unreadable }
        lock.withLock { entries[path] = Entry(stamp:stamp,status:status,digest:digest) }
        return status
    }

    /// An attachment is a redundant copy only for the exact same digest. The
    /// filename alone cannot tell us that a copy survived a restore intact.
    static func attachment(_ url:URL,digest:String,directory:URL) -> Status {
        let folder = directory.appendingPathComponent("note-attachments")
        var info = stat()
        guard Merge.valid(digest), url.standardizedFileURL.path == folder.appendingPathComponent(digest + ".png").standardizedFileURL.path,
              lstat(folder.path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              !ShotStorage.standard.owns(url) else { return .unreadable }
        guard lstat(url.path,&info) == 0 else { return errno == ENOENT ? .missing : .unreadable }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return .unreadable }
        if info.st_size == 0 { return .changed }
        return inspect(path:url.path,digest:digest,force:false)
    }

    /// Keep any damaged copy in the same private library. A swap leaves both
    /// versions recoverable even if the app quits during repair.
    @discardableResult static func ensureAttachment(_ url:URL,digest:String,directory:URL,
                                                   source:() throws -> Data) throws -> Bool {
        let folder = directory.appendingPathComponent("note-attachments")
        guard Merge.valid(digest), url.standardizedFileURL.path == folder.appendingPathComponent(digest + ".png").standardizedFileURL.path,
              !ShotStorage.standard.owns(url) else { throw CocoaError(.fileWriteNoPermission) }
        let storage = ShotStorage(root:folder)
        try storage.prepare(folder)
        let before = Stamp(url.path,allowEmpty:true)
        let state = attachment(url,digest:digest,directory:directory)
        if state == .verified { return false }
        guard state == .missing || (state == .changed && before != nil) else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = try source()
        guard ShotRaster.digest(bytes) == digest, (try? ShotRaster.image(bytes)) != nil else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        if state == .missing { try ShotStorage.create(bytes,at:url); return true }
        let history = folder.appendingPathComponent("Recovered.noindex")
        try storage.prepare(history)
        let backup = history.appendingPathComponent(digest + "-" + UUID().uuidString + ".bin")
        try ShotStorage.create(bytes,at:backup)
        guard before == Stamp(url.path,allowEmpty:true),
              attachment(url,digest:digest,directory:directory) == .changed,
              renamex_np(backup.path,url.path,UInt32(RENAME_SWAP)) == 0 else {
            try? FileManager.default.removeItem(at:backup)
            throw CocoaError(.fileWriteUnknown)
        }
        return true
    }

    /// Check library files in one background pass. A second cycle normally does
    /// just one lstat per unchanged original and no image decoding.
    static func unchanged(_ pictures:[RemoteLibrary.Picture], local:[CaptureRecord], directory:URL,
                          attachments:Set<String>) async -> Set<String> {
        let worker = Task.detached(priority:.utility) { () -> Set<String> in
            var unchanged = Set<String>()
            let stamps = Dictionary(pictures.map { ($0.digest,$0.modifiedAt) },uniquingKeysWith:{ first,_ in first })
            for row in local {
                if Task.isCancelled { break }
                guard let stamp = stamps[row.id], !stamp.isEmpty, stamp == row.remoteStamp,
                      row.remoteConflict == nil, !row.requiresSync,
                      inspect(row,directory:directory) == .verified else { continue }
                if attachments.contains(row.id) {
                    let url = directory.appendingPathComponent("note-attachments").appendingPathComponent(row.id + ".png")
                    guard attachment(url,digest:row.id,directory:directory) == .verified else { continue }
                }
                unchanged.insert(row.id)
            }
            return unchanged
        }
        return await withTaskCancellationHandler(operation:{ await worker.value },onCancel:{ worker.cancel() })
    }

    static func scan(_ records:[CaptureRecord],directory:URL,
                     progress:(Report)->Void = { _ in }) throws -> Report {
        var report = Report()
        for record in records {
            try Task.checkCancellation()
            switch inspect(record,directory:directory,force:true) {
            case .verified: report.verified += 1
            case .missing: report.missing += 1
            case .changed: report.changed += 1
            case .unreadable: report.unreadable += 1
            }
            if report.count % 25 == 0 { progress(report) }
        }
        try Task.checkCancellation()
        return report
    }
}

extension WebsiteCapture {
    func checkOriginals() {
        guard auditTask == nil else { return }
        let list = records
        let directory = storage
        let token = UUID()
        auditID = token
        auditProgress = 0
        auditReport = nil
        auditTask = Task {
            let worker = Task.detached(priority:.utility) {
                try OriginalAudit.scan(list,directory:directory) { current in
                    Task { @MainActor in
                        if self.auditID == token { self.auditProgress = current.count }
                    }
                }
            }
            let report = try? await withTaskCancellationHandler(operation:{ try await worker.value },
                                                                 onCancel:{ worker.cancel() })
            guard self.auditID == token else { return }
            self.auditID = nil
            self.auditReport = report
            self.auditTask = nil
            self.auditProgress = nil
        }
    }
    func cancelAudit() {
        auditID = nil
        auditTask?.cancel()
        auditTask = nil
        auditProgress = nil
        auditReport = nil
    }
}
